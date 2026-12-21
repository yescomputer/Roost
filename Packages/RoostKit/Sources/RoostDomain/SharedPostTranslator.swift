import Foundation
public import RoostIdentity
import Synchronization

/// Only translators with a reusable cache can warm it for offscreen rows.
package protocol PostTranslationPrefetching: PostTranslating {
  func prefetch(_ request: PostTranslationRequest) async
  func savedTranslation(for request: PostTranslationRequest) async -> Translation?
}

/// Bounded, session-owned and optionally persistent translation reuse across previews, details,
/// and quotes. Coalesces duplicate concurrent reads, supports cache-bypassing retry/retranslate,
/// and prevents stale in-flight responses from overwriting newer retries or cleared caches.
public actor SharedPostTranslator: PostTranslationPrefetching {
  private struct InFlightEntry {
    let generation: UInt64
    let task: Task<Translation, any Error>
    var readers = 0
  }

  /// The most recent translations, least recently used first. Behind a lock rather than the
  /// actor so a row can draw one in its first frame (`cachedTranslation(for:)`).
  private struct Memory {
    var values: [TranslationCacheKey: Translation] = [:]
    var order: [TranslationCacheKey] = []

    mutating func remove(where predicate: (TranslationCacheKey) -> Bool) {
      for key in order where predicate(key) { values.removeValue(forKey: key) }
      order.removeAll(where: predicate)
    }
  }

  private let source: any PostTranslating
  private let persistentCache: (any TranslationCaching)?
  private nonisolated let memory = Mutex(Memory())
  private var inFlight: [TranslationCacheKey: InFlightEntry] = [:]
  private var providerClearEpochs: [String: UInt64] = [:]
  private var globalClearEpoch: UInt64 = 0
  private var nextGeneration: UInt64 = 0
  private var foregroundReads = 0
  private var prefetchReads = 0
  private var waiting: [UUID: CheckedContinuation<Void, Never>] = [:]

  public init(
    source: any PostTranslating,
    persistentCache: (any TranslationCaching)? = nil
  ) {
    self.source = source
    self.persistentCache = persistentCache
  }

  public func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
    -> Translation
  {
    try await translate(request, forceRefresh: false)
  }

  public func translate(
    _ request: PostTranslationRequest, forceRefresh: Bool
  ) async throws(PostTranslationError) -> Translation {
    foregroundReads += 1
    defer {
      foregroundReads -= 1
      resumePrefetches()
    }
    return try await read(request, forceRefresh: forceRefresh)
  }

  /// Visible calls never queue behind speculative reads. Keep the slot until the shared
  /// request finishes, even if its original page disappears and a visible row takes over.
  package func prefetch(_ request: PostTranslationRequest) async {
    let global = globalClearEpoch
    let provider = providerClearEpochs[request.providerKey]
    while foregroundReads > 0 || prefetchReads >= 2 {
      guard !Task.isCancelled else { return }
      let id = UUID()
      await withTaskCancellationHandler {
        await withCheckedContinuation { waiting[id] = $0 }
      } onCancel: {
        Task { await self.cancelWait(id) }
      }
    }
    guard !Task.isCancelled, global == globalClearEpoch,
      provider == providerClearEpochs[request.providerKey],
      inFlight[TranslationCacheKey(request)] == nil
    else { return }
    prefetchReads += 1
    defer {
      prefetchReads -= 1
      resumePrefetches()
    }
    var speculative = request
    speculative.priority = .prefetch
    _ = try? await read(speculative, forceRefresh: false)
  }

  private func cancelWait(_ id: UUID) {
    waiting.removeValue(forKey: id)?.resume()
  }

  private func resumePrefetches() {
    guard foregroundReads == 0, prefetchReads < 2, !waiting.isEmpty else { return }
    let pending = waiting.values
    waiting.removeAll()
    for waiter in pending { waiter.resume() }
  }

  /// History may inspect local results, but cannot start or join a provider request.
  package func savedTranslation(for request: PostTranslationRequest) async -> Translation? {
    let key = TranslationCacheKey(request)
    if let value = cachedTranslation(for: request) { return value }
    let global = globalClearEpoch
    let provider = providerClearEpochs[key.providerKey]
    guard !Task.isCancelled, let disk = await persistentCache?.read(key),
      !Task.isCancelled, global == globalClearEpoch,
      provider == providerClearEpochs[key.providerKey], disk.applies(to: key.sourceRevision)
    else { return nil }
    return cachedTranslation(for: request) ?? disk
  }

  private func read(
    _ request: PostTranslationRequest, forceRefresh: Bool
  ) async throws(PostTranslationError) -> Translation {
    let key = TranslationCacheKey(request)

    if !forceRefresh {
      if let existing = inFlight[key] {
        return try await awaitResult(
          existing, for: key, cancellable: request.isArticle || Translation.isX(request.providerKey)
        )
      }
      if let saved = readMemory(key), saved.applies(to: request.textRevision) {
        return saved
      }
      if let persistentCache {
        let globalBefore = globalClearEpoch
        let providerBefore = providerClearEpochs[request.providerKey] ?? 0
        let disk = await persistentCache.read(key)
        guard !Task.isCancelled, globalClearEpoch == globalBefore,
          (providerClearEpochs[request.providerKey] ?? 0) == providerBefore
        else { throw .failed }
        if let existing = inFlight[key] {
          return try await awaitResult(
            existing, for: key,
            cancellable: request.isArticle || Translation.isX(request.providerKey))
        }
        if let saved = readMemory(key), saved.applies(to: request.textRevision) {
          return saved
        }
        if let disk, disk.applies(to: request.textRevision) {
          storeMemory(disk, for: key)
          return disk
        }
      }
    } else {
      inFlight[key]?.task.cancel()
    }

    nextGeneration &+= 1
    let generation = nextGeneration
    let source = self.source
    let task = Task<Translation, any Error> {
      try Task.checkCancellation()
      let result = try await source.translate(request, forceRefresh: forceRefresh)
      guard result.applies(to: request.textRevision) else { throw PostTranslationError.failed }
      return result
    }
    let entry = InFlightEntry(generation: generation, task: task)
    inFlight[key] = entry

    defer {
      if inFlight[key]?.generation == generation {
        inFlight.removeValue(forKey: key)
      }
    }
    let result = try await awaitResult(
      entry, for: key, cancellable: request.isArticle || Translation.isX(request.providerKey))
    guard inFlight[key]?.generation == generation else { throw .failed }
    storeMemory(result, for: key)
    await persistentCache?.write(result, for: key)
    guard inFlight[key]?.generation == generation else { throw .failed }
    return result
  }

  /// Clears cached entries for a single provider (e.g. `"x"` or `"cloud:<uuid>"`), preventing
  /// already in-flight requests for that provider from repopulating the cleared cache.
  public func clearCache(forProviderKey providerKey: String) async {
    providerClearEpochs[providerKey, default: 0] &+= 1
    memory.withLock { $0.remove { $0.providerKey == providerKey } }
    for (key, entry) in inFlight where key.providerKey == providerKey {
      entry.task.cancel()
      inFlight.removeValue(forKey: key)
    }
    await persistentCache?.clear(providerKey: providerKey)
  }

  /// Clears all cached translations across every provider.
  public func clearAllCache() async {
    globalClearEpoch &+= 1
    memory.withLock { $0 = Memory() }
    for entry in inFlight.values {
      entry.task.cancel()
    }
    inFlight.removeAll()
    await persistentCache?.clearAll()
  }

  /// Clears cached translations belonging to a removed account.
  public func removeAccount(_ account: AccountID) async {
    globalClearEpoch &+= 1
    memory.withLock { $0.remove { $0.owner.id == account } }
    for (key, entry) in inFlight where key.owner.id == account {
      entry.task.cancel()
      inFlight.removeValue(forKey: key)
    }
    await persistentCache?.removeAccount(account)
  }

  public func cachedEntryCount(providerKey: String? = nil) async -> Int {
    if let persistentCache {
      return await persistentCache.entryCount(providerKey: providerKey)
    }
    return memory.withLock { memory in
      guard let providerKey else { return memory.values.count }
      return memory.values.keys.filter { $0.providerKey == providerKey }.count
    }
  }

  public nonisolated func cachedTranslation(for request: PostTranslationRequest) -> Translation? {
    memory.withLock { $0.values[TranslationCacheKey(request)] }
      .flatMap { $0.applies(to: request.textRevision) ? $0 : nil }
  }

  private func readMemory(_ key: TranslationCacheKey) -> Translation? {
    memory.withLock { memory in
      guard let value = memory.values[key] else { return nil }
      if let index = memory.order.firstIndex(of: key) {
        memory.order.remove(at: index)
        memory.order.append(key)
      }
      return value
    }
  }

  private func storeMemory(_ value: Translation, for key: TranslationCacheKey) {
    memory.withLock { memory in
      if let index = memory.order.firstIndex(of: key) {
        memory.order.remove(at: index)
      }
      memory.order.append(key)
      memory.values[key] = value
      while memory.order.count > 128 {
        memory.values.removeValue(forKey: memory.order.removeFirst())
      }
    }
  }

  // A long paragraph can issue several requests. Stop the remaining batches when the
  // last interested row leaves, but let a visible reader take over a prefetch.
  private func awaitResult(_ entry: InFlightEntry, for key: TranslationCacheKey, cancellable: Bool)
    async throws(PostTranslationError) -> Translation
  {
    if cancellable { inFlight[key]?.readers += 1 }
    do {
      let value = try await withTaskCancellationHandler {
        try await entry.task.value
      } onCancel: {
        if cancellable {
          Task { await self.releaseReader(key, generation: entry.generation) }
        }
      }
      guard !entry.task.isCancelled else { throw PostTranslationError.failed }
      return value
    } catch let error as PostTranslationError {
      throw error
    } catch {
      throw .failed
    }
  }

  private func releaseReader(_ key: TranslationCacheKey, generation: UInt64) {
    guard inFlight[key]?.generation == generation else { return }
    inFlight[key]?.readers -= 1
    if inFlight[key]?.readers == 0 {
      inFlight.removeValue(forKey: key)?.task.cancel()
    }
  }
}
