import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

/// X's own GIF search inside the composer. Pages belong to one query, category and account; a
/// late page is dropped and a failure keeps the page already on screen.
@MainActor @Observable
public final class GifSearchModel {
  public private(set) var category: GifCategory = .trending
  public private(set) var items: [GifCandidate] = []
  public private(set) var query = ""
  public private(set) var loading = false
  public private(set) var loadingMore = false
  public private(set) var failed = false
  /// True once a search returned an empty page or a page without a next cursor.
  public private(set) var reachedEnd = false
  @ObservationIgnored public private(set) var nextCursor: String?
  /// Every cursor this search has already used; a cycle (A → B → A) ends paging.
  @ObservationIgnored private var usedCursors: Set<String> = []
  /// The query the shown rows belong to.
  @ObservationIgnored private var itemsQuery: String?
  @ObservationIgnored private let source: (any GifSearching)?
  @ObservationIgnored private let owner: AccountRef
  @ObservationIgnored private let clock: any RequestClock
  @ObservationIgnored private var token = UUID()
  @ObservationIgnored private var work: Task<Void, Never>?

  public init(
    source: (any GifSearching)?, owner: AccountRef,
    clock: any RequestClock = MonotonicRequestClock()
  ) {
    self.source = source
    self.owner = owner
    self.clock = clock
  }
  deinit { work?.cancel() }

  public var canSearch: Bool { source != nil }
  public var canLoadMore: Bool { nextCursor != nil && !loading && !loadingMore && !reachedEnd }

  public func loadCategory() async {
    await load(reset: true)
  }

  public func search(_ text: String) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed != query else { return }
    // The previous rows stay while the next query waits out its debounce; its first page
    // replaces them, and a failed first page clears them.
    query = trimmed
    nextCursor = nil
    usedCursors = []
    reachedEnd = false
    failed = false
    token = UUID()
    let captured = token
    work?.cancel()
    loading = true
    loadingMore = false
    work = Task { @MainActor [weak self, clock] in
      do {
        try await clock.sleep(for: .milliseconds(300))
        try Task.checkCancellation()
        guard let self, self.token == captured else { return }
        await self.load(reset: true)
      } catch {}
    }
  }

  public func loadMore() async {
    guard canLoadMore, let cursor = nextCursor else { return }
    await load(reset: false, cursor: cursor)
  }

  /// Retries what failed: the next page from its cursor, or the first page.
  public func retry() async {
    if canLoadMore { await loadMore() } else { await load(reset: true) }
  }

  private func load(reset: Bool, cursor: String? = nil) async {
    guard let source else { return }
    token = UUID()
    let captured = token
    let query = query
    if reset {
      loading = true
      failed = false
      reachedEnd = false
    } else {
      loadingMore = true
      failed = false
    }
    defer {
      if token == captured {
        loading = false
        loadingMore = false
      }
    }
    do {
      let page: GifPage
      if query.isEmpty {
        // A category was observed with no caller-supplied variables; only the first page can
        // be requested, so a category never pages even when the response names a cursor.
        page = try await source.category(category, owner: owner)
      } else {
        page = try await source.search(query, cursor: cursor, owner: owner)
      }
      guard token == captured, self.query == query else { return }
      if reset {
        items = []
        failed = false
      }
      let known = Set(items.map(\.assetID))
      for item in page.items where !known.contains(item.assetID) {
        items.append(item)
      }
      // End paging on a missing cursor or an empty page, and on any cursor this search has
      // already used: a cycle such as A → B → A would otherwise loop forever.
      if query.isEmpty || page.items.isEmpty {
        nextCursor = nil
        reachedEnd = true
      } else if let next = page.nextCursor, !next.isEmpty, !usedCursors.contains(next) {
        usedCursors.insert(next)
        nextCursor = next
        reachedEnd = false
      } else {
        nextCursor = nil
        reachedEnd = true
      }
    } catch {
      guard token == captured else { return }
      failed = true
      if reset {
        // Rows from another query never stay under this one after its read failed.
        if itemsQuery != query { items = [] }
        nextCursor = nil
        reachedEnd = true
      }
      // A failed next page keeps its cursor, so Retry continues where paging stopped.
      return
    }
    itemsQuery = query
  }

  public func stop() {
    token = UUID()
    work?.cancel()
    work = nil
    loading = false
    loadingMore = false
  }
}

/// The photo tag picker. X's own search marks people who cannot be tagged; those rows are shown
/// disabled and the model refuses them even when a caller skips the interface.
@MainActor @Observable
public final class PhotoTagModel {
  public private(set) var text = ""
  public private(set) var people: [TypeaheadUser] = []
  public private(set) var loading = false
  public private(set) var failed = false
  @ObservationIgnored private let source: (any TypeaheadSearching)?
  @ObservationIgnored private let owner: AccountRef
  @ObservationIgnored private let clock: any RequestClock
  @ObservationIgnored private var token = UUID()
  @ObservationIgnored private var work: Task<Void, Never>?

  public init(
    source: (any TypeaheadSearching)?, owner: AccountRef,
    clock: any RequestClock = MonotonicRequestClock()
  ) {
    self.source = source
    self.owner = owner
    self.clock = clock
  }
  deinit { work?.cancel() }

  public var canSearch: Bool { source != nil }

  public func update(_ value: String) {
    text = value
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    work?.cancel()
    token = UUID()
    // The earlier rows stay while the new prefix waits out its debounce; its answer replaces
    // them, and a failed read clears them so they never stand for the new prefix.
    failed = false
    guard !trimmed.isEmpty else {
      people = []
      loading = false
      return
    }
    let captured = token
    work = Task { @MainActor [weak self, clock] in
      do {
        try await clock.sleep(for: .milliseconds(250))
        try Task.checkCancellation()
        guard let self, self.token == captured, let source = self.source else { return }
        self.loading = true
        self.failed = false
        defer { if self.token == captured { self.loading = false } }
        let results = try await source.typeahead(
          context: .photoTagging, text: "@" + trimmed, owner: self.owner)
        guard self.token == captured else { return }
        self.people = results.users
      } catch {
        guard let self, self.token == captured, !(error is CancellationError) else { return }
        self.people = []
        self.failed = true
      }
    }
  }

  public func stop() {
    token = UUID()
    work?.cancel()
    work = nil
    loading = false
  }
}

/// The search page's server suggestions. They sit beside the local history and never replace
/// it: a failed or empty read simply leaves no server rows.
@MainActor @Observable
public final class SearchSuggestionModel {
  public private(set) var people: [TypeaheadUser] = []
  public private(set) var topics: [String] = []
  /// A failed suggestion read is silent in the interface; tests and the caller can see it.
  public private(set) var failed = false
  @ObservationIgnored private let clock: any RequestClock
  @ObservationIgnored private var token = UUID()
  @ObservationIgnored private var work: Task<Void, Never>?

  public init(clock: any RequestClock = MonotonicRequestClock()) {
    self.clock = clock
  }
  deinit { work?.cancel() }

  public func update(text: String, account: AccountRef, source: (any TypeaheadSearching)?) {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    work?.cancel()
    token = UUID()
    failed = false
    // The earlier rows stay while the new prefix waits out its debounce; a failed read clears
    // them, so query A's rows never stand under query B.
    guard !trimmed.isEmpty, let source else {
      people = []
      topics = []
      return
    }
    let captured = token
    work = Task { @MainActor [weak self, clock] in
      do {
        try await clock.sleep(for: .milliseconds(250))
        try Task.checkCancellation()
        guard let self, self.token == captured else { return }
        let results = try await source.typeahead(
          context: .searchBox, text: trimmed, owner: account)
        guard self.token == captured else { return }
        self.people = results.users
        self.topics = results.topics.map(\.topic)
      } catch {
        guard let self, self.token == captured, !(error is CancellationError) else { return }
        // A failed suggestion read is silent; the local history stays as it was.
        self.people = []
        self.topics = []
        self.failed = true
      }
    }
  }

  public func cancel() {
    token = UUID()
    work?.cancel()
    work = nil
    people = []
    topics = []
    failed = false
  }
}
