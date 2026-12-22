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

/// Every query reads the same few posts.
private actor HomeBarScriptedSource: TimelineDataSource {
  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    let query = ticket.binding.query
    let authorID = UserIdentity(userID: "home-bar-author")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Author")
    author.username = .value("author")
    var entries: [TimelineEntry] = []
    var posts: [PostPatch] = []
    for index in 0..<12 {
      let postID = PostIdentity(postID: "home-bar-\(index)")
      var patch = PostPatch(id: postID)
      patch.author = .value(authorID)
      patch.createdAt = .value(Date(timeIntervalSince1970: 1_700_000_000 - Double(index * 60)))
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: "[#\(index)] " + String(repeating: "A line of Home text. ", count: 6),
            textRevision: "rev-1", indexUnit: .utf16)))
      posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "entry-\(index)"),
          sortIndex: String(100_000 - index),
          content: .item(.post(.present(postID), repost: nil))))
    }
    var delta = EntityDelta()
    delta.users = [author]
    delta.posts = posts
    let batch = NormalizedBatch(
      entities: delta,
      patch: TimelinePatch(
        query: query, direction: ticket.direction, instructions: [.clear, .add(entries)]),
      issues: [])
    let lease = RequestLease(
      credential: CredentialRef(
        account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: ticket.generation)
    return TimelineReadDelivery(batch: batch, lease: lease, receivedAt: Date())
  }

  func validate(_ lease: RequestLease) {}
  func release(_ lease: RequestLease) {}
}

private actor HomeBarStubImages: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) async throws -> LoadedImage {
    throw ImageLoadError.unavailable
  }
}

@MainActor private struct HomeBarHostView: View {
  let account: AccountRef
  let reader: TimelineReader
  let preferences: PreferencesModel
  let navigation: SceneNavigation
  let dynamicType: DynamicTypeSize

  var body: some View {
    NavigationStack {
      HomeTimelinePage(
        account: account, reader: reader, images: HomeBarStubImages(),
        mediaEnvironment: MediaEnvironment(
          isExpensive: false, isConstrained: false, isLowPower: false),
        preferences: preferences, pinned: [], navigation: navigation, manage: {}
      )
      .navigationTitle("Home")
      .navigationBarTitleDisplayMode(.inline)
    }
    .transformEnvironment(\.readingServices) {
      $0.preferences = preferences
      $0.inlinePlaybackPool = InlinePlaybackPool()
    }
    .environment(
      \.timelineFilters,
      TimelineFilters(account: account.id, revision: 1, rules: .empty, settled: true)
    )
    .environment(\.networkPath, NetworkPathState(generation: 1, isSatisfied: true))
    .environment(\.scenePhase, .active)
    .environment(\.timelinePageVisible, true)
    .environment(\.timelineOverlayPresented, false)
    .environment(\.dynamicTypeSize, dynamicType)
  }
}

@Suite(.serialized)
@MainActor
struct HomeFeedBarTests {
  private let owner = AccountRef(id: AccountID(userID: "home-feed-bar"), sessionGeneration: 1)

  private func controllers(in root: UIViewController) -> [TimelineCollectionViewController] {
    var found: [TimelineCollectionViewController] = []
    if let controller = root as? TimelineCollectionViewController { found.append(controller) }
    for child in root.children { found.append(contentsOf: controllers(in: child)) }
    return found
  }

  private func views<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
    (view as? T).map { [$0] } ?? [] + view.subviews.flatMap { views(type, in: $0) }
  }

  private func firstRowTop(of controller: TimelineCollectionViewController, in window: UIWindow)
    -> CGFloat?
  {
    let collection = controller.collectionView
    collection.layoutIfNeeded()
    guard collection.numberOfSections > 0, collection.numberOfItems(inSection: 0) > 0,
      let attributes = collection.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))
    else { return nil }
    return collection.convert(attributes.frame, to: window).minY
  }

  /// Hosts Home and returns, once its list shows rows, the navigation bar's frame, whether a
  /// horizontal scroll view (the timelines' row) sits in it, the list's own top safe area and
  /// its first row's top, all in window coordinates.
  private func layout(_ dynamicType: DynamicTypeSize) async throws -> (
    bar: CGRect, rowInBar: Bool, listTopInset: CGFloat, firstRow: CGFloat
  ) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      RoostCacheDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: HomeBarScriptedSource())
    let persistence = try await PersistenceActor.open(inMemory: true)
    let preferences = PreferencesModel(store: PreferenceStore(persistence: persistence))
    await preferences.loadDevice()
    preferences.select(owner)
    try await waitForNativeFrame { preferences.accountState != .loading }

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: HomeBarHostView(
        account: owner, reader: reader, preferences: preferences,
        navigation: SceneNavigation(), dynamicType: dynamicType))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    func active() -> TimelineCollectionViewController? {
      controllers(in: host).first { ($0.currentInput?.rows.count ?? 0) >= 10 }
    }
    try await waitForNativeFrame {
      guard let controller = active() else { return false }
      return firstRowTop(of: controller, in: window) != nil
    }
    for _ in 0..<4 { try await nextNativeFrame() }
    let controller = try #require(active())
    let navigationBar = try #require(views(UINavigationBar.self, in: window).first)
    let barFrame = navigationBar.convert(navigationBar.bounds, to: window)
    let rowInBar = views(UIScrollView.self, in: navigationBar).contains {
      $0.bounds.height < barFrame.height + 1
    }
    let layout = (
      barFrame, rowInBar, controller.additionalSafeAreaInsets.top,
      try #require(firstRowTop(of: controller, in: window))
    )
    let models = controllers(in: host).compactMap { $0.currentInput?.model }
    window.isHidden = true
    window.rootViewController = nil
    for model in models { await model.stop()?.value }
    return layout
  }

  @Test(.timeLimit(.minutes(1)))
  func timelinesTakeTheBarsMiddleAndTheListStartsRightUnderTheBar() async throws {
    let home = try await layout(.large)
    #expect(home.rowInBar)
    // No second row over the list: nothing but the bar above the first post.
    #expect(home.listTopInset <= 0.5)
    #expect(home.firstRow >= home.bar.maxY - 0.5)
    #expect(home.firstRow <= home.bar.maxY + 1)
  }

  @Test(.timeLimit(.minutes(1)))
  func accessibilitySizesKeepTheTitleAndMoveTheTimelinesToARowOverThePage() async throws {
    let home = try await layout(.accessibility3)
    #expect(!home.rowInBar)
    // The menu row is fixed over the page and the list starts under it.
    #expect(home.listTopInset >= ReadingStyle.minimumTap)
    #expect(home.firstRow >= home.bar.maxY + ReadingStyle.minimumTap - 0.5)
  }

  @Test func barShowsShortNamesForTheBuiltInTimelinesAndKeepsFullNamesElsewhere() {
    let pinned = PinnedTimelineItem(id: "pin-1", title: "Synthetic list", route: .list("l1"))
    let items = HomeTimelinePage.feedItems(
      pinned: [pinned], hidesForYou: false, choosesOrder: true)
    #expect(items.map(\.id) == [.home(.ranked), .home(.latest), .pinned("pin-1")])
    #expect(items[0].shownTitle(in: .navigationBar) == Text("For You (Home bar)"))
    #expect(items[0].shownTitle(in: .page) == Text("For You"))
    #expect(items[0].title == Text("For You"))
    #expect(items[1].shownTitle(in: .navigationBar) == Text("Following (Home bar)"))
    #expect(items[1].title == Text("Following"))
    // A pinned timeline has one name.
    #expect(items[2].shownTitle(in: .navigationBar) == Text(verbatim: "Synthetic list"))

    let withoutForYou = HomeTimelinePage.feedItems(
      pinned: [], hidesForYou: true, choosesOrder: true)
    #expect(withoutForYou.map(\.id) == [.home(.latest)])

    // Following is one item whichever order it shows in.
    let popular = HomeTimelinePage.feedItems(
      pinned: [pinned], hidesForYou: false, choosesOrder: true, following: .popular)
    #expect(popular.map(\.id) == [.home(.ranked), .followingPopular, .pinned("pin-1")])
    #expect(popular[1].identifier == "home-feed-latest")
    // Its name says the order when it is not by time.
    #expect(popular[1].title == Text("Following · Popular"))
    #expect(
      popular[1].shownTitle(in: .navigationBar) == Text("Following · Popular (Home bar)"))
  }

  @Test func timelineOptionsOfferPostTypesOnlyForATimelineThatCanHideThem() {
    let home = QueryIdentity(account: owner.id, timeline: .home, sort: "latest")
    let loading = HomeTimelineOptions(query: nil, account: owner, action: nil, manage: {})
    let ready = HomeTimelineOptions(query: home, account: owner, action: nil, manage: {})
    #expect(!loading.showsPostTypes)
    #expect(ready.showsPostTypes)
    // Following's popular order hides the same post types as its newest-first order.
    let popular = HomeTimelineOptions(
      query: TimelineQuery.followingPopular(account: owner.id).cacheKey, account: owner,
      action: nil, manage: {})
    #expect(popular.showsPostTypes && popular.followingOrder == nil)
  }

  @Test func cachedContentNoticeTakesTheTopBarWhenTheBarShowsNoTitle() {
    let surface = TimelineScrollSurfaceState()
    let titled = TimelineReadingStatusInputs(
      hasContent: true, offline: false, saved: true, failed: false)
    let untitled = TimelineReadingStatusInputs(
      hasContent: true, offline: false, saved: true, failed: false, titleShown: false)
    #expect(
      titled.placement(
        supportsChrome: true, exposureIsActive: true, reduceMotion: false, surface: surface)
        == .savedSubtitle)
    #expect(
      untitled.placement(
        supportsChrome: true, exposureIsActive: true, reduceMotion: false, surface: surface)
        == .bar)
  }
}
