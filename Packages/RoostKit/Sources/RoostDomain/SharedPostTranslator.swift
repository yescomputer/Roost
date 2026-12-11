import Foundation
public import RoostIdentity

/// Bounded, session-owned and optionally persistent translation reuse across previews, details,
/// and quotes. Coalesces duplicate concurrent reads, supports cache-bypassing retry/retranslate,
/// and prevents stale in-flight responses from overwriting newer retries or cleared caches.
public actor SharedPostTranslator: PostTranslating {
  private struct InFlightEntry {
    let generation: UInt64
    let task: Task<Translation, any Error>
  }

  private let source: any PostTranslating
  private let persistentCache: (any TranslationCaching)?
  private var memoryCache: [TranslationCacheKey: Translation] = [:]
  private var memoryOrder: [TranslationCacheKey] = []
  private var inFlight: [TranslationCacheKey: InFlightEntry] = [:]
  private var providerClearEpochs: [String: UInt64] = [:]
  private var globalClearEpoch: UInt64 = 0
  private var nextGeneration: UInt64 = 0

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
    let key = TranslationCacheKey(request)

    if !forceRefresh {
      if let existing = inFlight[key] {
        return try await awaitResult(existing.task)
      }
      if let saved = readMemory(key), saved.applies(to: request.textRevision) {
        return saved
      }
      if let persistentCache {
        let globalBefore = globalClearEpoch
        let providerBefore = providerClearEpochs[request.providerKey] ?? 0
        let disk = await persistentCache.read(key)
        guard globalClearEpoch == globalBefore,
          (providerClearEpochs[request.providerKey] ?? 0) == providerBefore
        else { throw .failed }
        if let existing = inFlight[key] {
          return try await awaitResult(existing.task)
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
    inFlight[key] = InFlightEntry(generation: generation, task: task)

    defer {
      if inFlight[key]?.generation == generation {
        inFlight.removeValue(forKey: key)
      }
    }
    let result = try await awaitResult(task)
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
    let matching = memoryOrder.filter { $0.providerKey == providerKey }
    for key in matching {
      memoryCache.removeValue(forKey: key)
    }
    memoryOrder.removeAll { $0.providerKey == providerKey }
    for (key, entry) in inFlight where key.providerKey == providerKey {
      entry.task.cancel()
      inFlight.removeValue(forKey: key)
    }
    await persistentCache?.clear(providerKey: providerKey)
  }

  /// Clears all cached translations across every provider.
  public func clearAllCache() async {
    globalClearEpoch &+= 1
    memoryCache.removeAll()
    memoryOrder.removeAll()
    for entry in inFlight.values {
      entry.task.cancel()
    }
    inFlight.removeAll()
    await persistentCache?.clearAll()
  }

  /// Clears cached translations belonging to a removed account.
  public func removeAccount(_ account: AccountID) async {
    globalClearEpoch &+= 1
    let matching = memoryOrder.filter { $0.owner.id == account }
    for key in matching {
      memoryCache.removeValue(forKey: key)
    }
    memoryOrder.removeAll { $0.owner.id == account }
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
    guard let providerKey else { return memoryCache.count }
    return memoryCache.keys.filter { $0.providerKey == providerKey }.count
  }

  private func readMemory(_ key: TranslationCacheKey) -> Translation? {
    guard let value = memoryCache[key] else { return nil }
    if let index = memoryOrder.firstIndex(of: key) {
      memoryOrder.remove(at: index)
      memoryOrder.append(key)
    }
    return value
  }

  private func storeMemory(_ value: Translation, for key: TranslationCacheKey) {
    if let index = memoryOrder.firstIndex(of: key) {
      memoryOrder.remove(at: index)
    }
    memoryOrder.append(key)
    memoryCache[key] = value
    while memoryOrder.count > 128 {
      memoryCache.removeValue(forKey: memoryOrder.removeFirst())
    }
  }

  private func awaitResult(_ task: Task<Translation, any Error>) async throws(PostTranslationError)
    -> Translation
  {
    do {
      let value = try await task.value
      guard !task.isCancelled else { throw PostTranslationError.failed }
      return value
    } catch let error as PostTranslationError {
      throw error
    } catch {
      throw .failed
    }
  }
}
