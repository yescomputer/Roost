import Foundation
import Observation
import RoostDomain
import RoostIdentity

@MainActor @Observable
final class ReadingHistoryModel {
  private(set) var entries: [ReadingHistoryEntry] = []
  private(set) var retentionDays = 90
  private(set) var loading = false
  private(set) var changing = false
  private(set) var failed = false
  private(set) var unreadableCount = 0
  let owner: AccountRef?
  private var isInvalidated = false
  private(set) var query = ReadingHistoryQuery()
  private var cursor: ReadingHistoryCursor?
  private var operation = UUID()
  private let store: any ReadingHistoryStoring
  private var searchTask: Task<Void, Never>?
  var hasMore: Bool { cursor != nil }
  init(store: any ReadingHistoryStoring, owner: AccountRef? = nil) {
    self.store = store
    self.owner = owner
  }

  func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    query = ReadingHistoryQuery()
    searchTask?.cancel()
    operation = UUID()
    entries = []
    retentionDays = 90
    cursor = nil
    loading = false
    changing = false
    failed = false
    unreadableCount = 0
  }
  func search(_ query: ReadingHistoryQuery) {
    if changing {
      self.query = query
      return
    }
    searchTask?.cancel()
    // Invalidate an already running query as soon as typing changes, before debounce.
    operation = UUID()
    searchTask = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
      await self?.load(query)
    }
  }
  func refreshExisting() async {
    guard !isInvalidated, let owner, !changing, !loading, !entries.isEmpty else { return }
    let activeQuery = query
    let token = UUID()
    operation = token
    do {
      let refreshed = try await Self.fetchRefreshedEntries(
        from: entries, store: store, owner: owner, matching: activeQuery, now: Date())
      guard !isInvalidated, operation == token, self.owner == owner, query == activeQuery,
        !Task.isCancelled
      else { return }
      entries = refreshed
    } catch {
      if !isInvalidated, operation == token, self.owner == owner, !Task.isCancelled {
        failed = true
      }
    }
  }
  @concurrent private nonisolated static func fetchRefreshedEntries(
    from current: [ReadingHistoryEntry], store: any ReadingHistoryStoring, owner: AccountRef,
    matching query: ReadingHistoryQuery, now: Date
  ) async throws -> [ReadingHistoryEntry] {
    try Task.checkCancellation()
    let ids = current.map(\.id)
    let updated = try await store.entries(ids, owner: owner, now: now)
    try Task.checkCancellation()
    return try refreshedEntries(from: current, updated: updated, matching: query)
  }
  private nonisolated static func refreshedEntries(
    from current: [ReadingHistoryEntry], updated: [ReadingHistoryEntry],
    matching query: ReadingHistoryQuery
  ) throws -> [ReadingHistoryEntry] {
    var values = [PostIdentity: ReadingHistoryEntry](minimumCapacity: updated.count)
    for (index, entry) in updated.enumerated() {
      if index.isMultiple(of: 256) { try Task.checkCancellation() }
      values[entry.id] = entry
    }
    let trimmedText = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
    let hasText = !trimmedText.isEmpty
    let kind = query.kind
    let since = query.since
    guard hasText || kind != nil || since != nil else {
      var result: [ReadingHistoryEntry] = []
      result.reserveCapacity(min(current.count, values.count))
      for (index, existing) in current.enumerated() {
        if index.isMultiple(of: 256) { try Task.checkCancellation() }
        if let entry = values[existing.id] { result.append(entry) }
      }
      return result
    }
    let textHasNewline = hasText && trimmedText.contains(where: \.isNewline)
    var result: [ReadingHistoryEntry] = []
    for (index, existing) in current.enumerated() {
      if index.isMultiple(of: 256) { try Task.checkCancellation() }
      guard let entry = values[existing.id] else { continue }
      if let since, entry.lastObservedAt < since { continue }
      if let kind, !(entry.content?.kinds ?? [.unknown]).contains(kind) { continue }
      if hasText,
        !matchesSearchText(entry.content, query: trimmedText, hasNewline: textHasNewline)
      {
        continue
      }
      result.append(entry)
    }
    return result
  }
  private nonisolated static func matchesSearchText(
    _ content: ReadingHistoryContent?, query: String, hasNewline: Bool
  ) -> Bool {
    guard let content else { return false }
    if hasNewline {
      let searchable = [
        content.text, content.linkTitle, content.authorName, content.authorHandle,
      ].compactMap(\.self)
        .joined(separator: "\n")
      return searchable.localizedStandardContains(query)
    }
    if let text = content.text, text.localizedStandardContains(query) { return true }
    if let title = content.linkTitle, title.localizedStandardContains(query) { return true }
    if let authorName = content.authorName, authorName.localizedStandardContains(query) {
      return true
    }
    if let authorHandle = content.authorHandle, authorHandle.localizedStandardContains(query) {
      return true
    }
    return false
  }
  func load(_ query: ReadingHistoryQuery, more: Bool = false) async {
    guard !isInvalidated, let owner, !changing, !more || (!loading && cursor != nil) else { return }
    let next = more ? cursor : nil
    if self.query != query { entries = [] }
    self.query = query
    let token = UUID()
    operation = token
    loading = true
    failed = false
    defer { if operation == token { loading = false } }
    do {
      let page: ReadingHistoryPage
      if more, !entries.isEmpty {
        page = try await Self.loadMorePage(
          store: store, owner: owner, query: query, cursor: next, existing: entries, now: Date())
      } else {
        page = try await store.read(
          owner: owner, query: query, cursor: next, limit: 50, now: Date())
      }
      guard !isInvalidated, operation == token, self.owner == owner, !Task.isCancelled else {
        return
      }
      if more {
        if !page.entries.isEmpty { entries.append(contentsOf: page.entries) }
        unreadableCount += page.unreadableCount
      } else {
        entries = page.entries
        unreadableCount = page.unreadableCount
      }
      cursor = page.next
      retentionDays = page.retentionDays
    } catch ReadingHistoryError.changed {
      guard !isInvalidated, operation == token, !Task.isCancelled else { return }
      cursor = nil
      failed = true
    } catch {
      guard !isInvalidated, operation == token, !Task.isCancelled else { return }
      failed = true
    }
  }
  @concurrent private nonisolated static func loadMorePage(
    store: any ReadingHistoryStoring, owner: AccountRef, query: ReadingHistoryQuery,
    cursor: ReadingHistoryCursor?, existing: [ReadingHistoryEntry], now: Date
  ) async throws -> ReadingHistoryPage {
    try Task.checkCancellation()
    let page = try await store.read(
      owner: owner, query: query, cursor: cursor, limit: 50, now: now)
    guard !page.entries.isEmpty else { return page }
    try Task.checkCancellation()
    let appended = try unseenEntries(from: page.entries, excluding: existing)
    return ReadingHistoryPage(
      entries: appended, next: page.next, retentionDays: page.retentionDays,
      unreadableCount: page.unreadableCount)
  }
  private nonisolated static func unseenEntries(
    from incoming: [ReadingHistoryEntry], excluding existing: [ReadingHistoryEntry]
  ) throws -> [ReadingHistoryEntry] {
    var remaining = Set<PostIdentity>(minimumCapacity: incoming.count)
    for entry in incoming { remaining.insert(entry.id) }
    let initialCount = remaining.count
    for (index, entry) in existing.enumerated() {
      if index.isMultiple(of: 256) { try Task.checkCancellation() }
      remaining.remove(entry.id)
      if remaining.isEmpty { return [] }
    }
    guard remaining.count < initialCount else { return incoming }
    return incoming.filter { remaining.contains($0.id) }
  }
  /// A user-confirmed local mutation completes for its captured account. Late UI results do
  /// not appear after navigating to another account.
  func erase(_ post: PostIdentity?) async {
    // One removed post leaves the loaded pages and the reading place as they are.
    await change(reload: post == nil) {
      try await $0.delete(post, owner: $1, now: Date())
    }
    guard let post, !failed, !changing else { return }
    entries.removeAll { $0.id == post }
  }
  func retain(days: Int) async {
    await change {
      try await $0.setRetention(days: days, owner: $1, now: Date())
    }
  }
  private func change(
    reload: Bool = true, _ action: (any ReadingHistoryStoring, AccountRef) async throws -> Void
  ) async {
    guard !isInvalidated, let owner, !changing else { return }
    searchTask?.cancel()
    let token = UUID()
    operation = token
    changing = true
    loading = false
    failed = false
    do {
      try await action(store, owner)
      guard operation == token, self.owner == owner else { return }
      changing = false
      if reload { await load(query) }
    } catch {
      guard operation == token, self.owner == owner else { return }
      changing = false
      failed = true
    }
  }
}
