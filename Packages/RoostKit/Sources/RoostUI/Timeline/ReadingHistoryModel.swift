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
    guard !isInvalidated, let owner, !changing, !loading else { return }
    let token = operation
    do {
      let updated = try await store.entries(entries.map(\.id), owner: owner, now: Date())
      guard operation == token, self.owner == owner, !Task.isCancelled else { return }
      let values = Dictionary(uniqueKeysWithValues: updated.map { ($0.id, $0) })
      entries = entries.compactMap { values[$0.id] }.filter { entry in
        let text = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let content = entry.content
        let searchable = [content?.text, content?.authorName, content?.authorHandle].compactMap(
          \.self
        ).joined(separator: "\n")
        return (text.isEmpty || searchable.localizedStandardContains(text))
          && (query.kind.map { (content?.kinds ?? [.unknown]).contains($0) } ?? true)
          && (query.since.map { entry.lastObservedAt >= $0 } ?? true)
      }
    } catch {
      if operation == token, !Task.isCancelled { failed = true }
    }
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
      let page = try await store.read(
        owner: owner, query: query, cursor: next, limit: 50, now: Date())
      guard operation == token, self.owner == owner, !Task.isCancelled else { return }
      if more {
        let known = Set(entries.map(\.id))
        entries.append(contentsOf: page.entries.filter { !known.contains($0.id) })
        unreadableCount += page.unreadableCount
      } else {
        entries = page.entries
        unreadableCount = page.unreadableCount
      }
      cursor = page.next
      retentionDays = page.retentionDays
    } catch ReadingHistoryError.changed {
      guard operation == token, !Task.isCancelled else { return }
      cursor = nil
      failed = true
    } catch {
      guard operation == token, !Task.isCancelled else { return }
      failed = true
    }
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
