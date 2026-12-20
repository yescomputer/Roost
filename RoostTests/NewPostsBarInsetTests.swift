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
    var cursors: [CursorPosition: FieldInput<TimelineCursor>] = [
      .top: .value(TimelineCursor(token: "top"))
    ]
    for entry in pair.0 {
      if case .item(.cursor(let position, let cursor)) = entry.content {
        cursors[position] = .value(cursor)
      }
    }
    let batch = NormalizedBatch(
      entities: pair.1,
      patch: TimelinePatch(
        query: ticket.binding.query, direction: ticket.direction,
        instructions: [.add(pair.0)], cursors: cursors),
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

  @Test func refreshPreferencesAreIndependentAndPersist() async throws {
    let store = PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true))
    let preferences = PreferencesModel(store: store)
    await preferences.loadDevice()
    #expect(preferences.followingPosition == .keepPosition)
    #expect(preferences.otherPosition == .showNewest)
    preferences.set(.followingRefreshPosition, value: RefreshPosition.showNewest.rawValue)
    await preferences.flush()
    #expect(preferences.otherPosition == .showNewest)
    preferences.set(.otherRefreshPosition, value: RefreshPosition.keepPosition.rawValue)
    await preferences.flush()
    let restored = PreferencesModel(store: store)
    await restored.loadDevice()
    #expect(restored.followingPosition == .showNewest)
    #expect(restored.otherPosition == .keepPosition)
  }

  @Test func foldedUpdatesExpandFromEitherSideAndNeverRefoldOnDuplicateRefresh() throws {
    let feed = QueryIdentity(account: owner.id, timeline: .home, sort: "latest")
    var state = TimelineState(query: feed)
    state.entries = makePosts(query: feed, items: (0..<90).map { ("p\($0)", "\(100 - $0)") }).0
    let rows = state.entries.map {
      TimelineEntryRow(id: $0.id, pinned: false, children: [], occurrences: [])
    }
    let unread = Set(rows.map(\.id))
    var head = HomeFeedUpdates()
    state.lastRefresh = TimelineReadReceipt(startedAt: .now, issues: [])
    head.reconcile(
      query: feed, rows: rows, unread: unread, previous: TimelineState(query: feed), state: state)
    let projection = head.project(rows)
    let groups = projection.filter { !$0.foldedEntries.isEmpty }
    #expect(groups.map { $0.foldedEntries.count } == [30, 30, 14])
    let batch = try #require(groups.first?.foldedEntries)
    head.reveal(Set(batch.prefix(10)))
    head.reveal(Set(batch.suffix(10)))
    let previous = state
    state.lastRefresh = TimelineReadReceipt(startedAt: .now, issues: [])
    head.reconcile(query: feed, rows: rows, unread: unread, previous: previous, state: state)
    #expect(head.pending.count == 54)
    let unrolled = head.project(rows).flatMap {
      $0.foldedEntries.isEmpty ? [$0.id] : $0.foldedEntries
    }
    #expect(unrolled == rows.map(\.id))
    state.lastRefresh = TimelineReadReceipt(startedAt: .now, issues: [], showLatest: true)
    head.reconcile(query: feed, rows: rows, unread: [], previous: previous, state: state)
    #expect(head.pending.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  func recommendationBufferAndAutomaticThrottle() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      RoostCacheDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "ranked")
    let source = NewPostsScriptedSource([
      makePosts(query: query, items: [("old", "1")]),
      makePosts(query: query, items: [("fresh", "2"), ("old", "1")]),
    ])
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    defer { model.stop() }
    model.start(query: query, account: owner, reader: reader)
    try await waitForNativeFrame { model.rows.count == 1 && !model.awaitingRefresh }
    model.load(.refresh, reason: .automatic)
    try await waitForNativeFrame { model.rows.count == 2 && !model.awaitingRefresh }
    #expect(model.feedUpdates.buffered)
    #expect(model.feedUpdates.pending == [model.rows[0].id])
    #expect(model.feedUpdates.project(model.rows).map(\.id) == [model.rows[1].id])
    model.visibleEntries([model.rows[1].id], renderingID: model.renderingID)
    #expect(model.hasNewPosts && model.newPostCount == 1)
    model.load(.refresh, reason: .automatic)
    #expect(!model.awaitingRefresh)
    #expect(model.consumeNewPosts(renderingID: model.renderingID))
    #expect(model.feedUpdates.pending.isEmpty)
    #expect(await source.requests.count == 2)
    await model.refresh(showLatest: true)
    #expect(await source.requests.count == 3)
    await model.stop()?.value
  }

  @Test(.timeLimit(.minutes(1)), arguments: [0, 2])
  func gapPrefetchResumesFromEitherSideAfterInterruption(side: Int) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      RoostCacheDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "latest")
    var first = makePosts(query: query, items: [("a", "3"), ("c", "1")])
    first.0.insert(
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "gap"), sortIndex: "2",
        content: .item(.cursor(.gap("gap"), TimelineCursor(token: "next")))), at: 1)
    let source = NewPostsScriptedSource([first, makePosts(query: query, items: [("b", "2")])])
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    defer { model.stop() }
    model.start(query: query, account: owner, reader: reader)
    try await waitForNativeFrame { model.rows.count == 3 && !model.awaitingRefresh }
    let token = model.renderingID
    model.visibleEntries([model.rows[side].id], renderingID: token)
    #expect(model.nearbyGap()?.id == "gap")
    model.sceneActivity(false, renderingID: token)
    #expect(model.nearbyGap() == nil)
    #expect(await source.requests.count == 1)
    model.sceneActivity(true, renderingID: token)
    try await waitForNativeFrame {
      model.rows.map(\.id.entryID) == ["entry-a", "entry-b", "entry-c"]
    }
    let tickets = await source.requests
    #expect(tickets.map(\.direction) == [.refresh, .middle("gap")])
    #expect(tickets.last?.cursor?.token == "next")
    await model.stop()?.value
  }

  @Test func foregroundAgeUsesShorterGateWithoutChangingCacheAge() {
    let now = Date()
    let model = TimelinePageModel(now: { now })
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "latest")
    model.input = query
    model.displayedState = TimelineState(query: query)
    model.displayedState?.fetchedAt = now.addingTimeInterval(-89)
    #expect(!model.needsForegroundRefresh)
    model.displayedState?.fetchedAt = now.addingTimeInterval(-90)
    #expect(model.needsForegroundRefresh)
    #expect(!model.refreshGate.isStale(fetchedAt: model.state?.fetchedAt, now: now))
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
    await model.stop()?.value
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
    await model.stop()?.value
  }

  private func withMountedFeed(
    sort: String = "chronological", prefix: Int = 0,
    _ check:
      @MainActor (TimelineCollectionViewController, NewPostsScriptedSource) async throws -> Void
  ) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      RoostCacheDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: sort)
    let posts = makePosts(query: query, items: (1...40).map { ("p-\($0)", "\(1000 - $0)") })
    let additions = makePosts(
      query: query, items: (0..<prefix).map { ("added-\($0)", "\(2000 - $0)") })
    let source = NewPostsScriptedSource(prefix > 0 ? [posts, additions] : [posts])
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
    await model.stop()?.value
  }

  @Test(.timeLimit(.minutes(1)))
  func rankedBufferDoesNotInsertAPlaceholderAboveTheFirstPost() async throws {
    try await withMountedFeed(sort: "ranked", prefix: 28) { controller, source in
      let input = try #require(controller.currentInput)
      let original = try #require(controller.captureCurrentVisualAnchor())
      await input.model.refresh(showLatest: false)
      try await waitForNativeFrame {
        input.model.newPostCount == 28
          && controller.currentInput?.pageState?.revision == input.model.state?.revision
      }
      #expect(controller.currentInput?.rows.map(\.id) == input.rows.map(\.id))
      let retained = try #require(controller.captureCurrentVisualAnchor())
      #expect(retained.itemID == original.itemID)
      #expect(abs(retained.intraRowOffset - original.intraRowOffset) < 1)
      #expect(input.model.consumeNewPosts(renderingID: input.renderingID))
      try await waitForNativeFrame { controller.currentInput?.rows.count == 68 }
      #expect(controller.currentInput?.rows.first?.id.entryID == "entry-added-0")
      #expect(await source.requests.count == 2)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [2, 3, 45])
  func followingPullRevealsSmallChangesAndRetainsLargerOnes(count: Int) async throws {
    try await withMountedFeed(sort: "latest", prefix: count) { controller, source in
      let input = try #require(controller.currentInput)
      let cv = controller.collectionView
      let original = try #require(controller.captureCurrentVisualAnchor())
      cv.setContentOffset(CGPoint(x: 0, y: -cv.adjustedContentInset.top - 120), animated: false)
      controller.finishPullToRefresh()
      try await waitForNativeFrame {
        controller.refreshTask == nil && input.model.rows.count == 40 + count
          && controller.currentInput?.rows.first?.id.entryID == "entry-added-0"
      }
      for _ in 0..<25 { try await nextNativeFrame() }
      #expect(await source.requests.last?.showLatest == false)
      if count <= 2 {
        #expect(controller.isAtTopForReselection)
        #expect(input.model.newPostCount == 0)
      } else {
        #expect(controller.captureCurrentVisualAnchor()?.itemID == original.itemID)
        #expect(input.model.newPostCount == count)
      }
      if count == 45 {
        let groups = try #require(
          controller.currentInput?.rows.filter { !$0.foldedEntries.isEmpty })
        let group = try #require(groups.first)
        input.model.revealUpdates(Set(group.foldedEntries.suffix(10)))
        try await waitForNativeFrame {
          controller.currentInput?.rows.first { !$0.foldedEntries.isEmpty }?.foldedEntries.count
            == 19
        }
        #expect(controller.captureCurrentVisualAnchor()?.itemID == original.itemID)
      }
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func pullAllowsSmallRetreatAndCancelsOnLargeRetreat() async throws {
    try await withMountedFeed { controller, source in
      let cv = controller.collectionView
      let top = -cv.adjustedContentInset.top
      for distance: CGFloat in [100, 65, 100, 82] {
        cv.setContentOffset(CGPoint(x: 0, y: top - distance), animated: false)
        controller.updatePullReadiness()
        if distance == 65 {
          controller.finishPullToRefresh()
          #expect(controller.refreshTask == nil)
        }
      }
      controller.finishPullToRefresh()
      try await waitForNativeFrame { controller.refreshTask == nil }
      #expect(await source.requests.count == 2)
    }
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
