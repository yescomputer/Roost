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

private actor NewPostsScriptedSource: TimelineDataSource {
  private let deliveries: [([TimelineEntry], EntityDelta)]
  private var index = 0
  private var failure: URLError.Code?
  private(set) var requests: [TimelineLoadTicket] = []
  func failNext(_ code: URLError.Code) { failure = code }

  init(_ deliveries: [([TimelineEntry], EntityDelta)]) {
    self.deliveries = deliveries
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    requests.append(ticket)
    if let failure {
      self.failure = nil
      throw URLError(failure)
    }
    let pair = deliveries[min(index, max(0, deliveries.count - 1))]
    if index + 1 < deliveries.count { index += 1 }
    let batch = NormalizedBatch(
      entities: pair.1,
      patch: TimelinePatch(
        query: ticket.binding.query, direction: ticket.direction,
        instructions: [.add(pair.0)], cursors: [.top: .value(TimelineCursor(token: "top"))]),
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

private actor NewPostsStubImages: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) async throws -> LoadedImage {
    throw ImageLoadError.unavailable
  }
}

@MainActor
@Observable
private final class NewPostsFrameBox {
  var buttonFrame: CGRect?
}

@MainActor
private struct NewPostsHostView: View {
  let query: QueryIdentity
  let account: AccountRef
  let reader: TimelineReader
  let model: TimelinePageModel
  let preferences: PreferencesModel
  let pool: InlinePlaybackPool
  let box: NewPostsFrameBox

  var body: some View {
    NavigationStack {
      TimelinePageView(
        query: query,
        account: account,
        reader: reader,
        images: NewPostsStubImages(),
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
        model: model
      )
      .onPreferenceChange(TimelineNewPostsFrameKey.self) { frame in
        box.buttonFrame = frame
      }
    }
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
}

@Suite(.serialized)
@MainActor
struct NewPostsBarInsetTests {
  private let owner = AccountRef(id: AccountID(userID: "new-posts-inset"), sessionGeneration: 1)

  private func findCollectionController(in root: UIViewController)
    -> TimelineCollectionViewController?
  {
    if let controller = root as? TimelineCollectionViewController { return controller }
    for child in root.children {
      if let found = findCollectionController(in: child) { return found }
    }
    return nil
  }

  private func makePosts(
    query: QueryIdentity, items: [(id: String, sort: String)]
  ) -> ([TimelineEntry], EntityDelta) {
    let authorID = UserIdentity(userID: "author-1")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Author One")
    author.username = .value("author1")
    var entries: [TimelineEntry] = []
    var posts: [PostPatch] = []
    for (idx, item) in items.enumerated() {
      let postID = PostIdentity(postID: item.id)
      var patch = PostPatch(id: postID)
      patch.author = .value(authorID)
      patch.createdAt = .value(Date(timeIntervalSince1970: 1_700_000_000 + Double(idx * 60)))
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: String(repeating: "Post \(item.id) line.\n", count: 8),
            textRevision: "rev-\(item.id)", indexUnit: .utf16)))
      posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "entry-\(item.id)"),
          sortIndex: item.sort,
          content: .item(.post(.present(postID), repost: nil))))
    }
    var delta = EntityDelta()
    delta.users = [author]
    delta.posts = posts
    return (entries, delta)
  }

  @Test(.timeLimit(.minutes(1)))
  func retriesKeepTheOriginalRefreshIntentUntilSuccess() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      RoostCacheDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "latest")
    let source = NewPostsScriptedSource([makePosts(query: query, items: [("first", "1")])])
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    defer { model.stop() }
    model.start(query: query, account: owner, reader: reader)
    try await waitForNativeFrame { model.rows.count == 1 && !model.awaitingRefresh }
    await source.failNext(.timedOut)
    await model.refresh(showLatest: true)
    model.retryRefresh()
    try await waitForNativeFrame { !model.awaitingRefresh }
    await source.failNext(.notConnectedToInternet)
    await model.refresh(showLatest: true)
    #expect(model.awaitingPathDirections == [.refresh])
    let token = model.renderingID
    model.sceneActivity(false, renderingID: token)
    model.networkPath(NetworkPathState(generation: 1, isSatisfied: true), renderingID: token)
    #expect(await source.requests.count == 4)
    model.sceneActivity(true, renderingID: token)
    try await waitForNativeFrame { !model.awaitingRefresh }
    #expect(model.awaitingPathDirections.isEmpty)
    await source.failNext(.timedOut)
    await model.refresh()
    model.retryRefresh()
    try await waitForNativeFrame { !model.awaitingRefresh }
    let tickets = await source.requests
    #expect(tickets.map(\.showLatest) == [false, true, true, true, true, false, false])
    #expect(tickets.map { $0.cursor != nil } == [false, false, false, false, false, true, true])
  }

  @Test(.timeLimit(.minutes(1)), arguments: [1, 90])
  func newPostsBarReservesBottomSafeAreaInsetWithoutShiftingScrollPosition(count: Int) async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      RoostCacheDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "latest")
    let initial = makePosts(
      query: query,
      items: (2...12).map { ("p-\($0)", "\(1000 - $0)") })
    let prefix = (1...count).map { ("new-\($0)", "\(1200 - $0)") }
    let updated = makePosts(
      query: query,
      items: prefix + (2...12).map { ("p-\($0)", "\(1000 - $0)") })
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: NewPostsScriptedSource([initial, updated]))
    let model = TimelinePageModel()
    let persistence = try await PersistenceActor.open(inMemory: true)
    let prefs = PreferencesModel(store: PreferenceStore(persistence: persistence))
    await prefs.loadDevice()
    let pool = InlinePlaybackPool()
    let box = NewPostsFrameBox()

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: NewPostsHostView(
        query: query, account: owner, reader: reader, model: model, preferences: prefs, pool: pool,
        box: box))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    try await waitForNativeFrame {
      guard let c = findCollectionController(in: host) else { return false }
      return (c.currentInput?.rows.count ?? 0) >= 11 && c.collectionView.contentSize.height > 1000
    }
    let controller = try #require(findCollectionController(in: host))

    // A long prefix makes the old offset point into unread rows during the diff.
    let targetOffset = CGPoint(x: 0, y: 500 - controller.collectionView.adjustedContentInset.top)
    controller.collectionView.setContentOffset(targetOffset, animated: false)
    controller.scrollViewDidScroll(controller.collectionView)
    try await nextNativeFrame()
    let baselineInset = controller.additionalSafeAreaInsets.bottom
    let baselineAnchor = try #require(controller.captureCurrentVisualAnchor())

    await model.refresh(showLatest: false)
    try await waitForNativeFrame { model.hasNewPosts && box.buttonFrame != nil }
    for _ in 0..<5 { try await nextNativeFrame() }

    #expect(model.newPostCount == count)
    let buttonFrame = try #require(box.buttonFrame)
    let insetAfter = controller.additionalSafeAreaInsets.bottom
    let anchorAfter = try #require(controller.captureCurrentVisualAnchor())
    let cv = controller.collectionView
    let visibleBottomInWindow =
      cv.convert(CGPoint(x: 0, y: cv.bounds.maxY - cv.adjustedContentInset.bottom), to: window).y

    // The docked bar must reserve real bottom safe-area inset and exclude itself from visible content.
    #expect(insetAfter >= baselineInset + buttonFrame.height - 0.5)
    #expect(visibleBottomInWindow <= buttonFrame.minY + 0.5)
    // The capsule is floating glass: it takes room, but the rows scroll on behind it with the
    // soft edge (only status bars fixed over the bottom make it hard).
    #expect(cv.bottomEdgeEffect.style === UIScrollEdgeEffect.Style.automatic)
    // Reading position stays anchored with zero drift when the bar appears.
    #expect(anchorAfter.itemID == baselineAnchor.itemID)
    #expect(abs(anchorAfter.intraRowOffset - baselineAnchor.intraRowOffset) <= 0.5)

    if count > 1 {
      // Once the list settles, real scrolling must still acknowledge visible rows.
      cv.setContentOffset(CGPoint(x: 0, y: cv.contentSize.height / 2), animated: false)
      cv.layoutIfNeeded()
      controller.scrollViewDidScroll(cv)
      try await waitForNativeFrame { (1..<count).contains(model.newPostCount) }
    }

    // Consuming new posts removes the docked bar and releases its bottom safe-area inset.
    #expect(model.consumeNewPosts(renderingID: model.renderingID))
    try await waitForNativeFrame {
      abs(controller.additionalSafeAreaInsets.bottom - baselineInset) <= 0.5
        && cv.bottomEdgeEffect.style === UIScrollEdgeEffect.Style.automatic
    }
  }

  private func withMountedFeed(
    _ check:
      @MainActor (TimelineCollectionViewController, NewPostsScriptedSource) async throws -> Void
  ) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      RoostCacheDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "chronological")
    let posts = makePosts(query: query, items: (1...40).map { ("p-\($0)", "\(1000 - $0)") })
    let source = NewPostsScriptedSource([posts])
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    let persistence = try await PersistenceActor.open(inMemory: true)
    let prefs = PreferencesModel(store: PreferenceStore(persistence: persistence))
    await prefs.loadDevice()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: NewPostsHostView(
        query: query, account: owner, reader: reader, model: model, preferences: prefs,
        pool: InlinePlaybackPool(), box: NewPostsFrameBox()))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await waitForNativeFrame {
      guard let c = findCollectionController(in: host) else { return false }
      return (c.currentInput?.rows.count ?? 0) >= 40
        && c.collectionView.contentSize.height > c.collectionView.bounds.height * 4
    }
    let controller = try #require(findCollectionController(in: host))
    try await waitForNativeFrame { !model.awaitingRefresh }
    try await check(controller, source)
  }

  @Test(.timeLimit(.minutes(1)))
  func releasePastTopRefreshesOnceAndIgnoresSmallBounces() async throws {
    try await withMountedFeed { controller, source in
      let cv = controller.collectionView
      let control = try #require(cv.refreshControl)
      let top = -cv.adjustedContentInset.top
      cv.setContentOffset(CGPoint(x: 0, y: top - 40), animated: false)
      controller.finishPullToRefresh()
      #expect(controller.refreshTask == nil)
      cv.setContentOffset(CGPoint(x: 0, y: top - 130), animated: false)
      controller.finishPullToRefresh()
      #expect(control.isRefreshing)
      controller.finishPullToRefresh()
      try await waitForNativeFrame { controller.refreshTask == nil && !control.isRefreshing }
      // A native refresh can finish before the drag that triggered it ends.
      cv.setContentOffset(CGPoint(x: 0, y: top - 130), animated: false)
      controller.finishPullToRefresh()
      #expect(controller.refreshTask == nil)
      let requests = await source.requests
      #expect(requests.count == 2)
      #expect(requests.last?.showLatest == true)
      #expect(requests.last?.cursor == nil)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func statusBarTapScrollsTheTimelineItselfStartingAScreenFromTheTop() async throws {
    try await withMountedFeed { controller, _ in
      let cv = controller.collectionView
      let screen = cv.bounds.height
      cv.setContentOffset(
        CGPoint(x: 0, y: -cv.adjustedContentInset.top + screen * 3), animated: false)
      controller.scrollViewDidScroll(cv)
      try await nextNativeFrame()

      // The timeline takes the tap itself instead of the system's scroll.
      #expect(controller.scrollViewShouldScrollToTop(cv) == false)
      // From three screens down it starts one screen from the top, then scrolls the rest.
      #expect(cv.contentOffset.y <= -cv.adjustedContentInset.top + screen + 0.5)
      try await waitForNativeFrame {
        abs(cv.contentOffset.y + cv.adjustedContentInset.top) <= 0.5
      }
    }
  }
}
