import Foundation
import RoostDomain
import RoostIdentity
import SwiftData

/// Shared pure-read query, decoding, and account-row validation helpers reused by both
/// `ReadingPersistenceActor` (fast/fallback path) and `ReadingHistoryReadWorker` (offloaded path).
enum ReadingHistoryReadEngine {
  static func historyKey(_ post: PostIdentity) -> String {
    post.provider.rawValue + ":" + post.postID
  }

  static func validateAccountRecord(_ owner: AccountRef, in context: ModelContext) throws {
    // The account row is re-read on every call (a batch calls this once per owner): a re-login
    // advances it on another actor without notifying this one.
    let key = owner.id.storageKey
    var descriptor = FetchDescriptor<AccountRecord>(predicate: #Predicate { $0.key == key })
    descriptor.fetchLimit = 1
    if let row = try? context.fetch(descriptor).first {
      if row.pendingRemoval {
        throw ReadingHistoryError.superseded
      }
      if let rowGeneration = UInt64(row.generation), owner.sessionGeneration < rowGeneration {
        throw ReadingHistoryError.superseded
      }
    }
  }

  static func deduplicatedKeys(_ postKeys: [String]) -> [String] {
    var uniqueKeys: [String] = []
    uniqueKeys.reserveCapacity(postKeys.count)
    var seenKeys = Set<String>(minimumCapacity: postKeys.count)
    for postKey in postKeys where seenKeys.insert(postKey).inserted {
      uniqueKeys.append(postKey)
    }
    return uniqueKeys
  }

  static func fetchHistoryRowsChunk(
    _ chunk: [String], accountKey: String, since cutoff: Date?, in context: ModelContext
  ) throws -> [ReadingHistoryRecord] {
    if chunk.count == 1 {
      let postKey = chunk[0]
      let predicate: Predicate<ReadingHistoryRecord>
      if let cutoff {
        predicate = #Predicate<ReadingHistoryRecord> {
          $0.accountKey == accountKey && $0.observedAt >= cutoff && $0.postKey == postKey
        }
      } else {
        predicate = #Predicate<ReadingHistoryRecord> {
          $0.accountKey == accountKey && $0.postKey == postKey
        }
      }
      var descriptor = FetchDescriptor<ReadingHistoryRecord>(predicate: predicate)
      descriptor.fetchLimit = 1
      return try context.fetch(descriptor)
    }
    let predicate: Predicate<ReadingHistoryRecord>
    if let cutoff {
      predicate = #Predicate<ReadingHistoryRecord> {
        $0.accountKey == accountKey && $0.observedAt >= cutoff && chunk.contains($0.postKey)
      }
    } else {
      predicate = #Predicate<ReadingHistoryRecord> {
        $0.accountKey == accountKey && chunk.contains($0.postKey)
      }
    }
    return try context.fetch(FetchDescriptor<ReadingHistoryRecord>(predicate: predicate))
  }

  static func decodeEntry(_ row: ReadingHistoryRecord, decoder: JSONDecoder)
    -> (entry: ReadingHistoryEntry?, unreadable: Int)
  {
    guard let id = try? decoder.decode(PostIdentity.self, from: row.identity),
      row.postKey == historyKey(id), let status = ReadingHistoryStatus(rawValue: row.status)
    else {
      return (nil, 1)
    }
    let content = row.content.flatMap {
      try? decoder.decode(ReadingHistoryContent.self, from: $0)
    }
    let unreadable = row.content != nil && content == nil ? 1 : 0
    let entry = ReadingHistoryEntry(
      id: id, lastObservedAt: row.observedAt, observationOrder: row.observationOrder,
      content: content, status: content == nil && status == .saved ? .missing : status)
    return (entry, unreadable)
  }

  static func decodeEntriesChunk(
    _ chunk: [String], accountKey: String, cutoff: Date, decoder: JSONDecoder,
    in context: ModelContext, into decodedByKey: inout [String: ReadingHistoryEntry]
  ) throws {
    for row in try fetchHistoryRowsChunk(
      chunk, accountKey: accountKey, since: cutoff, in: context)
    where row.observedAt >= cutoff {
      if let entry = decodeEntry(row, decoder: decoder).entry {
        decodedByKey[row.postKey] = entry
      }
    }
  }

  /// The same query and decoder serve the writer's small requests and the separate
  /// reader's large requests. Only value types outlive the context used to fetch a chunk.
  struct EntryLookup {
    private let requested: [String]
    private let keys: [String]
    private let accountKey: String
    private let cutoff: Date
    private let decoder = JSONDecoder()
    private var decoded: [String: ReadingHistoryEntry] = [:]

    init(_ posts: [PostIdentity], accountKey: String, cutoff: Date) {
      requested = posts.map(historyKey)
      keys = deduplicatedKeys(requested)
      self.accountKey = accountKey
      self.cutoff = cutoff
      decoded.reserveCapacity(keys.count)
    }

    var starts: StrideTo<Int> {
      stride(from: 0, to: keys.count, by: ReadingPersistenceActor.historyLookupChunkSize)
    }

    mutating func read(at start: Int, in context: ModelContext) throws {
      try Task.checkCancellation()
      let end = min(start + ReadingPersistenceActor.historyLookupChunkSize, keys.count)
      let chunk = start == 0 && end == keys.count ? keys : Array(keys[start..<end])
      try decodeEntriesChunk(
        chunk, accountKey: accountKey, cutoff: cutoff, decoder: decoder, in: context,
        into: &decoded)
    }

    var entries: [ReadingHistoryEntry] { requested.compactMap { decoded[$0] } }
  }

  static func readPage(
    accountKey: String, policy: ReadingPersistenceActor.HistoryPolicy,
    query: ReadingHistoryQuery, trimmedText: String, cursor: ReadingHistoryCursor?,
    limit: Int, now: Date, in context: ModelContext
  ) throws -> ReadingHistoryPage {
    try Task.checkCancellation()
    // Reads filter expired rows; only cleanup and retention changes delete them.
    let cutoff = now.addingTimeInterval(-Double(policy.retentionDays) * 86_400)
    let kind = query.kind.map { "|" + $0.rawValue + "|" } ?? ""
    let since = max(cutoff, query.since ?? cutoff)
    let order = cursor?.order ?? Int64.max
    let ceiling = cursor?.ceiling ?? Int64.max
    var descriptor = FetchDescriptor<ReadingHistoryRecord>(
      predicate: #Predicate {
        $0.accountKey == accountKey && $0.observedAt >= since && $0.observationOrder < order
          && $0.observationOrder <= ceiling
          && (trimmedText.isEmpty || $0.searchText.localizedStandardContains(trimmedText))
          && (kind.isEmpty || $0.kinds.contains(kind))
      }, sortBy: [SortDescriptor(\.observationOrder, order: .reverse)])
    descriptor.fetchLimit = limit + 1
    let fetched = try context.fetch(descriptor)
    try Task.checkCancellation()
    let rows = Array(fetched.prefix(limit))
    let decoder = JSONDecoder()
    var unreadable = 0
    let entries = rows.compactMap { row -> ReadingHistoryEntry? in
      let decoded = decodeEntry(row, decoder: decoder)
      unreadable += decoded.unreadable
      return decoded.entry
    }
    let next =
      fetched.count > limit
      ? rows.last.map {
        ReadingHistoryCursor(
          revision: policy.revision, query: query, order: $0.observationOrder,
          ceiling: cursor?.ceiling ?? fetched.first?.observationOrder ?? 0)
      } : nil
    return ReadingHistoryPage(
      entries: entries, next: next, retentionDays: policy.retentionDays,
      unreadableCount: unreadable)
  }
}

/// Serial off-main-thread pure-read worker for heavy reading-history queries.
/// Uses a fresh local read-only `ModelContext` per read so no stale rows stay resident and
/// heavy scans never block tickets or exposure writes on `ReadingPersistenceActor`.
actor ReadingHistoryReadWorker {
  private let modelContainer: ModelContainer

  init(modelContainer: ModelContainer) {
    self.modelContainer = modelContainer
  }

  private static func isOnMainThread() -> Bool { Thread.isMainThread }

  private func makeReadContext(for owner: AccountRef) throws -> ModelContext {
    try Task.checkCancellation()
    let context = ModelContext(modelContainer)
    context.autosaveEnabled = false
    try ReadingHistoryReadEngine.validateAccountRecord(owner, in: context)
    return context
  }

  func readPage(
    owner: AccountRef, policy: ReadingPersistenceActor.HistoryPolicy,
    query: ReadingHistoryQuery, trimmedText: String, cursor: ReadingHistoryCursor?,
    limit: Int, now: Date, attempt: Int,
    afterFetch: (@Sendable (Int, Bool) async -> Void)?
  ) async throws -> ReadingHistoryPage {
    let context = try makeReadContext(for: owner)
    let page = try ReadingHistoryReadEngine.readPage(
      accountKey: owner.id.storageKey, policy: policy, query: query,
      trimmedText: trimmedText, cursor: cursor, limit: limit, now: now, in: context)
    if let afterFetch { await afterFetch(attempt, Self.isOnMainThread()) }
    return page
  }

  func readEntries(
    _ posts: [PostIdentity], owner: AccountRef, cutoff: Date, attempt: Int,
    afterChunk: (@Sendable (Int, Int, Bool) async -> Void)?
  ) async throws -> [ReadingHistoryEntry] {
    let context = try makeReadContext(for: owner)
    var lookup = ReadingHistoryReadEngine.EntryLookup(
      posts, accountKey: owner.id.storageKey, cutoff: cutoff)
    for (index, start) in lookup.starts.enumerated() {
      try lookup.read(at: start, in: context)
      if let afterChunk { await afterChunk(attempt, index, Self.isOnMainThread()) }
    }
    return lookup.entries
  }
}
