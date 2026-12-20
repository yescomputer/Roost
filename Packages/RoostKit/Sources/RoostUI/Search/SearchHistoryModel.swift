import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

/// Search history is optional local assistance. Failures never block the actual search.
@MainActor @Observable
public final class SearchHistoryModel {
  private var storedEntries: [RecentSearch] = []
  private let preferences: PreferencesModel
  var enabled: Bool {
    !isInvalidated && owner != nil && preferences.account == owner && preferences.saveSearchHistory
  }
  public var entries: [RecentSearch] { enabled ? storedEntries : [] }
  private(set) var clearFailed = false
  private(set) var clearing = false
  public private(set) var loading = false
  public private(set) var failed = false
  @ObservationIgnored private let store: any SearchHistoryStoring
  @ObservationIgnored let owner: AccountRef?
  private var isInvalidated = false
  @ObservationIgnored private var presentation = UUID()
  @ObservationIgnored private var readTask: Task<Void, Never>?
  @ObservationIgnored private var writeTask: Task<Void, Never>?
  private enum Change {
    case record(String, SearchResultFilter)
    case remove(UUID)
    case clear
  }

  public init(store: any SearchHistoryStoring, owner: AccountRef?, preferences: PreferencesModel) {
    self.preferences = preferences
    self.store = store
    self.owner = owner
  }
  deinit {
    readTask?.cancel()
  }
  /// The model's account session ended; it shows and accepts nothing more.
  public func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    reload()
  }
  public func reload() {
    readTask?.cancel()
    readTask = nil
    presentation = UUID()
    guard enabled, let owner else {
      storedEntries = []
      failed = false
      loading = false
      return
    }
    let token = presentation
    let pendingWrite = writeTask
    loading = true
    failed = false
    readTask = Task { @MainActor [weak self, store] in
      await pendingWrite?.value
      do {
        try Task.checkCancellation()
        await store.synchronize(owner)
        try Task.checkCancellation()
        let entries = try await store.read(owner: owner)
        guard let self, self.presentation == token, !Task.isCancelled else { return }
        self.storedEntries = entries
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
    guard enabled, !term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    enqueue(.record(term, filter))
  }
  /// Removing and clearing show at once, so the rows can leave in the person's own animation;
  /// the stored list then confirms them.
  public func clear() {
    guard !isInvalidated, owner != nil, !clearing else { return }
    clearing = true
    clearFailed = false
    storedEntries = []
    enqueue(.clear)
  }
  public func remove(_ entry: RecentSearch) {
    guard enabled else { return }
    storedEntries.removeAll { $0.id == entry.id }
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
    // All windows share this account queue. A clear follows any in-flight write, while
    // queued searches must still be allowed when they reach the store.
    writeTask = Task { @MainActor [weak self, store] in
      await previous?.value
      guard !Task.isCancelled else { return }
      defer {
        if case .clear = change { self?.clearing = false }
      }
      do {
        let entries: [RecentSearch]
        switch change {
        case .record(let term, let filter):
          guard self?.enabled == true else { return }
          entries = try await store.record(term, filter: filter, owner: owner)
        case .remove(let id):
          entries = try await store.remove(id, owner: owner)
        case .clear:
          try await store.clear(owner: owner)
          entries = []
        }
        guard let self, self.presentation == token, !Task.isCancelled else { return }
        self.storedEntries = entries
      } catch {
        if case .clear = change, self?.isInvalidated == false { self?.clearFailed = true }
        guard let self, self.presentation == token, !Task.isCancelled else { return }
        self.failed = true
      }
    }
  }
}
