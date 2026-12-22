import CoreGraphics
import Foundation
import Observation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPlatform
import RoostText
import SwiftUI
import Testing
import UIKit

@testable import RoostPersistence
@testable import RoostUI

/// Answers each read with the next delivery, the last one repeating; `age` dates it back.
private actor SearchFieldSource: TimelineDataSource {
  private let deliveries: [(rows: ([TimelineEntry], EntityDelta), age: TimeInterval)]
  private var index = 0
  private let delay: Duration

  init(
    _ deliveries: [(rows: ([TimelineEntry], EntityDelta), age: TimeInterval)],
    delay: Duration = .zero
  ) {
    self.deliveries = deliveries
    self.delay = delay
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    let delivery = deliveries[min(index, deliveries.count - 1)]
    index += 1
    if delay > .zero { try await Task.sleep(for: delay) }
    let batch = NormalizedBatch(
      entities: delivery.rows.1,
      patch: TimelinePatch(
        query: ticket.binding.query, direction: ticket.direction,
        instructions: [.clear, .add(delivery.rows.0)]),
      issues: [])
    let lease = RequestLease(
      credential: CredentialRef(
        account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: ticket.generation)
    return TimelineReadDelivery(
      batch: batch, lease: lease, receivedAt: Date().addingTimeInterval(-delivery.age))
  }

  func validate(_ lease: RequestLease) {}
  func release(_ lease: RequestLease) {}
}

private actor SearchFieldStubImages: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) async throws -> LoadedImage {
    throw ImageLoadError.unavailable
  }
}

@MainActor @Observable private final class SearchFieldHostState {
  var text = ""
  var presented = false
  var selection: SearchSelection?
  var tab = 1
  var idleRows = 1
}

/// The search tab as the shell and `SearchPage` build it: a search-role tab whose stack holds
/// the results under `pageSegments`, with the system field in the navigation bar.
@MainActor private struct SearchFieldHostView: View {
  @Bindable var state: SearchFieldHostState
  let account: AccountRef
  let reader: TimelineReader
  let preferences: PreferencesModel
  let pool: InlinePlaybackPool

  var body: some View {
    TabView(selection: $state.tab) {
      Tab("Home", systemImage: "house", value: 0) { Text(verbatim: "Home") }
      Tab("Search", systemImage: "magnifyingglass", value: 1, role: .search) {
        NavigationStack {
          page
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
        }
      }
    }
    .tabBarMinimizeBehavior(.onScrollDown)
    .transformEnvironment(\.readingServices) {
      $0.preferences = preferences
      $0.inlinePlaybackPool = pool
    }
    .environment(
      \.timelineFilters,
      TimelineFilters(account: account.id, revision: 1, rules: .empty, settled: true)
    )
    .environment(\.networkPath, NetworkPathState(generation: 1, isSatisfied: true))
    .environment(\.scenePhase, .active)
    .environment(\.timelinePageVisible, true)
    .environment(\.timelineOverlayPresented, false)
  }

  private var page: some View {
    Group {
      if let selection = state.selection {
        SearchResultsStack(
          selection: selection, reader: reader, images: SearchFieldStubImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false))
      } else {
        List {
          ForEach(0..<state.idleRows, id: \.self) { Text(verbatim: "Idle \($0)") }
        }
      }
    }
    .animation(
      SearchPage.contentAnimation(showingResults: state.selection != nil),
      value: state.selection != nil
    )
    .pageSegments {
      if state.presented || state.selection != nil {
        Text(verbatim: "Segments").frame(maxWidth: .infinity, minHeight: 32)
          .transition(.opacity)
      }
    }
    .animation(
      ReadingStyle.motion(reduced: false), value: state.presented || state.selection != nil
    )
    .stackedTimelineNavigation(query: state.selection?.query, account: account)
    .searchable(
      text: $state.text, isPresented: $state.presented,
      placement: SearchPage.fieldPlacement(showingResults: state.selection != nil),
      prompt: "Search"
    )
    .toolbar {
      if state.selection != nil {
        ToolbarItem(placement: .topBarLeading) {
          Button(role: .close) { state.selection = nil }
        }
      }
      ToolbarItem(placement: .topBarTrailing) {
        Button("Advanced", systemImage: "slider.horizontal.3") {}
      }
    }
  }
}

@Suite(.serialized)
@MainActor
struct SearchFieldAfterSubmitTests {
  private let owner = AccountRef(id: AccountID(userID: "search-field"), sessionGeneration: 1)

  private func controllers(in root: UIViewController) -> [TimelineCollectionViewController] {
    var found: [TimelineCollectionViewController] = []
    if let controller = root as? TimelineCollectionViewController { found.append(controller) }
    for child in root.children { found.append(contentsOf: controllers(in: child)) }
    return found
  }

  private func searchBar(in root: UIViewController) -> UISearchBar? {
    if let bar = root.navigationItem.searchController?.searchBar, bar.window != nil { return bar }
    for child in root.children { if let bar = searchBar(in: child) { return bar } }
    return nil
  }

  /// The idle page's own list, not a results timeline.
  private func idleScrollView(in view: UIView) -> UIScrollView? {
    if let scroll = view as? UIScrollView, scroll.bounds.height > 200,
      !(scroll.next is TimelineCollectionViewController),
      scroll.contentSize.height > scroll.bounds.height
    {
      return scroll
    }
    for sub in view.subviews { if let found = idleScrollView(in: sub) { return found } }
    return nil
  }

  private func makePosts(query: QueryIdentity, range: Range<Int>) -> ([TimelineEntry], EntityDelta)
  {
    let authorID = UserIdentity(userID: "author-search-field")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Author")
    author.username = .value("author_search_field")
    var entries: [TimelineEntry] = []
    var posts: [PostPatch] = []
    for index in range {
      let postID = PostIdentity(postID: "search-field-post-\(index)")
      var patch = PostPatch(id: postID)
      patch.author = .value(authorID)
      patch.createdAt = .value(Date(timeIntervalSince1970: 1_700_000_000 - Double(index * 60)))
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: "#\(index) " + String(repeating: "A line of result text. ", count: 6),
            textRevision: "rev-1", indexUnit: .utf16)))
      posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "entry-search-field-\(index)"),
          sortIndex: String(200_000 - index),
          content: .item(.post(.present(postID), repost: nil))))
    }
    var delta = EntityDelta()
    delta.users = [author]
    delta.posts = posts
    return (entries, delta)
  }

  @MainActor private struct Mounted {
    let window: UIWindow
    let host: UIViewController
    let previous: UIWindow?
    func unmount() {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
  }

  private func mount(_ state: SearchFieldHostState, reader: TimelineReader) async throws
    -> Mounted
  {
    let persistence = try await PersistenceActor.open(inMemory: true)
    let prefs = PreferencesModel(store: PreferenceStore(persistence: persistence))
    await prefs.loadDevice()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: SearchFieldHostView(
        state: state, account: owner, reader: reader, preferences: prefs,
        pool: InlinePlaybackPool()))
    window.rootViewController = host
    window.makeKeyAndVisible()
    for _ in 0..<6 { try await nextNativeFrame() }
    return Mounted(window: window, host: host, previous: previous)
  }

  /// Opens the field, types the term and submits it, as `SearchPage` does.
  private func submit(
    _ query: QueryIdentity, rows: Int, state: SearchFieldHostState, host: UIViewController
  ) async throws {
    state.text = query.filter
    state.presented = true
    for _ in 0..<12 { try await nextNativeFrame() }
    state.selection = SearchSelection(query: query, account: owner)
    state.presented = false
    try await waitForNativeFrame(timeout: .seconds(10)) {
      controllers(in: host).first?.currentInput?.rows.count == rows
    }
    for _ in 0..<30 { try await nextNativeFrame() }
  }

  private func endSearch(_ state: SearchFieldHostState) async throws {
    // As `SearchPage.endSearch`: the results leave at once, under no animation.
    SearchPage.withoutAnimation {
      state.selection = nil
      state.text = ""
    }
    for _ in 0..<12 { try await nextNativeFrame() }
  }

  /// The results sit at their top, X's first result first, with the field in the bar.
  private func expectFieldShownAtTop(_ host: UIViewController, firstEntry: String) throws {
    let controller = try #require(controllers(in: host).first)
    let collection = controller.collectionView
    #expect(abs(collection.contentOffset.y + collection.adjustedContentInset.top) <= 1)
    #expect(controller.currentInput?.rows.first?.id.entryID == firstEntry)
    let bar = try #require(searchBar(in: host))
    #expect(bar.bounds.height >= 40)
  }

  @Test(.timeLimit(.minutes(1)))
  func searchingAgainOpensAtXsNewFirstResultWithTheFieldShown() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      RoostCacheDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let query = QueryIdentity(account: owner.id, timeline: .search, filter: "SwiftUI")
    // The first visit is a day old by the second, when X ranks a new post first.
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: SearchFieldSource([
        (makePosts(query: query, range: 1..<15), 86_400),
        (makePosts(query: query, range: 0..<15), 0),
      ]))
    let state = SearchFieldHostState()
    let mounted = try await mount(state, reader: reader)
    defer { mounted.unmount() }

    try await submit(query, rows: 14, state: state, host: mounted.host)
    try expectFieldShownAtTop(mounted.host, firstEntry: "entry-search-field-1")
    try await endSearch(state)

    // The cached rows open first; X's read then puts a new post above them. Holding the old
    // first row in place scrolled the list by that post, and the bar folded the field away.
    try await submit(query, rows: 15, state: state, host: mounted.host)
    try expectFieldShownAtTop(mounted.host, firstEntry: "entry-search-field-0")
  }

  @Test(.timeLimit(.minutes(1)))
  func reopeningARecentSearchAfterReadingDownStaysAtTheTopWithTheFieldShown() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      RoostCacheDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let query = QueryIdentity(account: owner.id, timeline: .search, filter: "SwiftUI")
    // X answers after a moment, so the cached rows show first.
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: SearchFieldSource(
        [
          (makePosts(query: query, range: 0..<14), 86_400),
          (makePosts(query: query, range: 0..<14), 0),
        ], delay: .milliseconds(500)))
    let state = SearchFieldHostState()
    let mounted = try await mount(state, reader: reader)
    defer { mounted.unmount() }

    try await submit(query, rows: 14, state: state, host: mounted.host)
    // Reading down the results saves a position several rows in.
    let first = try #require(controllers(in: mounted.host).first)
    let collection = first.collectionView
    first.scrollViewWillBeginDragging(collection)
    collection.setContentOffset(
      CGPoint(x: 0, y: collection.contentOffset.y + 700), animated: false)
    first.scrollViewDidScroll(collection)
    first.scrollViewDidEndDragging(collection, willDecelerate: false)
    for _ in 0..<12 { try await nextNativeFrame() }
    #expect(first.currentInput?.model.currentViewport?.entryID != "entry-search-field-0")
    try await endSearch(state)

    // Chosen again from recent searches. The stale cache used to open at the saved row and the
    // read then jumped to the top: the bar took the jump down as a scroll and kept the field
    // folded away at the top, until a pull past the top.
    var furthestBelowTop: CGFloat = 0
    let watch = Task { @MainActor in
      while !Task.isCancelled {
        if let c = controllers(in: mounted.host).first, c !== first {
          let cv = c.collectionView
          furthestBelowTop = max(
            furthestBelowTop, cv.contentOffset.y + cv.adjustedContentInset.top)
        }
        try? await nextNativeFrame()
      }
    }
    state.text = query.filter
    state.selection = SearchSelection(query: query, account: owner)
    try await waitForNativeFrame(timeout: .seconds(10)) {
      controllers(in: mounted.host).first?.currentInput?.rows.count == 14
    }
    try await waitForNativeFrame(timeout: .seconds(10)) {
      controllers(in: mounted.host).first?.currentInput?.model.refreshShowsLatest == false
    }
    for _ in 0..<30 { try await nextNativeFrame() }
    watch.cancel()
    #expect(furthestBelowTop <= 1)
    try expectFieldShownAtTop(mounted.host, firstEntry: "entry-search-field-0")
  }

  /// An idle page long enough to scroll (many recent searches, large text) folded the system
  /// field away; a recent search chosen then opened its results with the term out of sight
  /// until a pull past the top (2026-12-19 walk-through).
  @Test(.timeLimit(.minutes(1)))
  func searchChosenAfterTheIdlePageScrolledShowsItsTermInTheField() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      RoostCacheDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let query = QueryIdentity(account: owner.id, timeline: .search, filter: "SwiftUI")
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: SearchFieldSource([(makePosts(query: query, range: 0..<14), 0)]))
    let state = SearchFieldHostState()
    state.idleRows = 60
    let mounted = try await mount(state, reader: reader)
    defer { mounted.unmount() }

    let idle = try #require(idleScrollView(in: mounted.window))
    for step in 1...8 {
      idle.setContentOffset(
        CGPoint(x: 0, y: -idle.adjustedContentInset.top + CGFloat(step) * 60), animated: false)
      try await nextNativeFrame()
    }
    for _ in 0..<12 { try await nextNativeFrame() }

    // Chosen from recent searches, as `SearchPage.choose` does.
    state.text = query.filter
    state.selection = SearchSelection(query: query, account: owner)
    try await waitForNativeFrame(timeout: .seconds(10)) {
      controllers(in: mounted.host).first?.currentInput?.rows.count == 14
    }
    for _ in 0..<30 { try await nextNativeFrame() }
    let bar = try #require(searchBar(in: mounted.host))
    #expect(bar.bounds.height >= 40)
    #expect(bar.text == query.filter)
    let barFrame = bar.convert(bar.bounds, to: mounted.window)
    #expect(barFrame.minY >= mounted.window.safeAreaInsets.top - 0.5)
    #expect(bar.alpha > 0.99 && !bar.isHidden)
  }
}
