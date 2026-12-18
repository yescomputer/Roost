import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

/// Search history is optional local assistance. Failures never block the actual search.
@MainActor @Observable
public final class SearchHistoryModel {
  public private(set) var entries: [RecentSearch] = []
  public private(set) var loading = false
  public private(set) var failed = false
  @ObservationIgnored private let store: any SearchHistoryStoring
  @ObservationIgnored let owner: AccountRef?
  @ObservationIgnored private var isInvalidated = false
  @ObservationIgnored private var presentation = UUID()
  @ObservationIgnored private var readTask: Task<Void, Never>?
  @ObservationIgnored private var writeTask: Task<Void, Never>?
  private enum Change {
    case record(String, SearchResultFilter)
    case remove(UUID)
    case clear
  }

  public init(store: any SearchHistoryStoring, owner: AccountRef? = nil) {
    self.store = store
    self.owner = owner
  }
  deinit {
    readTask?.cancel()
  }
  /// The page left the screen: an unfinished read stops, the shown entries stay and the model
  /// reloads on its next appearance. Submitted writes still finish.
  public func suspend() {
    guard readTask != nil || loading else { return }
    readTask?.cancel()
    readTask = nil
    presentation = UUID()
    loading = false
  }
  /// The model's account session ended; it shows and accepts nothing more.
  public func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    readTask?.cancel()
    readTask = nil
    presentation = UUID()
    entries = []
    failed = false
    loading = false
  }
  public func reload() {
    guard !isInvalidated, let owner else { return }
    readTask?.cancel()
    presentation = UUID()
    let token = presentation
    let pendingWrite = writeTask
    loading = true
    failed = false
    readTask = Task { @MainActor [weak self, store] in
      await pendingWrite?.value
      do {
        try Task.checkCancellation()
        await store.synchronize(owner)
        let entries = try await store.read(owner: owner)
        guard let self, self.presentation == token, !Task.isCancelled else { return }
        self.entries = entries
        self.loading = false
      } catch {
        guard let self, self.presentation == token, !Task.isCancelled else { return }
        self.loading = false
        self.failed = true
      }
    }
  }
  /// An exact term is not a suggestion once a filter is selected: switching result filters
  /// must not put the same recent search back over the results.
  public func matches(_ text: String, current: SearchResultFilter? = nil) -> [RecentSearch] {
    let prefix = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !prefix.isEmpty else { return entries }
    return entries.filter {
      $0.term.localizedStandardContains(prefix)
        && !(current != nil
          && $0.term.compare(prefix, options: .caseInsensitive) == .orderedSame)
    }
  }
  public func record(_ term: String, filter: SearchResultFilter) {
    guard !term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    enqueue(.record(term, filter))
  }
  /// Removing and clearing show at once, so the rows can leave in the person's own animation;
  /// the stored list then confirms them.
  public func clear() {
    guard !isInvalidated, owner != nil else { return }
    entries = []
    enqueue(.clear)
  }
  public func remove(_ entry: RecentSearch) {
    guard !isInvalidated, owner != nil else { return }
    entries.removeAll { $0.id == entry.id }
    enqueue(.remove(entry.id))
  }

  private func enqueue(_ change: Change) {
    guard !isInvalidated, let owner else { return }
    readTask?.cancel()
    readTask = nil
    loading = false
    failed = false
    presentation = UUID()
    let token = presentation
    let previous = writeTask
    // Explicitly submitted queries and clears finish for their captured account even if the
    // page closes. A new account/page only invalidates their presentation, not that local write.
    writeTask = Task { @MainActor [weak self, store] in
      await previous?.value
      guard !Task.isCancelled else { return }
      do {
        let entries: [RecentSearch]
        switch change {
        case .record(let term, let filter):
          entries = try await store.record(term, filter: filter, owner: owner)
        case .remove(let id):
          entries = try await store.remove(id, owner: owner)
        case .clear:
          try await store.clear(owner: owner)
          entries = []
        }
        guard let self, self.presentation == token, !Task.isCancelled else { return }
        self.entries = entries
      } catch {
        guard let self, self.presentation == token, !Task.isCancelled else { return }
        self.failed = true
      }
    }
  }
}
