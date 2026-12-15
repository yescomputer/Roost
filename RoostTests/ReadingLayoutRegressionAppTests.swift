import Foundation
import Observation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostText
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

private actor RegressionImages: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) throws -> LoadedImage { throw ImageLoadError.unavailable }
}

private actor ControlledDetailSource: TimelineDataSource {
  enum Step: Sendable {
    case suspendAndFail(any Error)
    case succeed([TimelineEntry], EntityDelta)
  }
  private var steps: [Step]
  private var continuation: CheckedContinuation<Void, Never>?
  private var released = false
  private(set) var fetchCount = 0

  init(_ steps: [Step]) { self.steps = steps }

  func release() {
    released = true
    continuation?.resume()
    continuation = nil
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    fetchCount += 1
    let step = steps.isEmpty ? .suspendAndFail(URLError(.timedOut)) : steps.removeFirst()
    switch step {
    case .suspendAndFail(let error):
      if !released {
        await withCheckedContinuation { continuation = $0 }
      }
      released = false
      throw error
    case .succeed(let entries, let delta):
      let batch = NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: ticket.binding.query, direction: ticket.direction,
          instructions: [.add(entries)]), issues: [])
      let lease = RequestLease(
        credential: CredentialRef(
          account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation)
      return TimelineReadDelivery(batch: batch, lease: lease, receivedAt: Date())
    }
  }

  func validate(_ lease: RequestLease) {}
  func release(_ lease: RequestLease) {}
}

private actor PopulatedNotificationSource: TimelineDataSource {
  private var refreshes: [String: Int] = [:]

  func refreshCount(for child: String?) -> Int { refreshes[child ?? "all"] ?? 0 }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    let query = ticket.binding.query
    let key = query.child ?? "all"
    let count = (refreshes[key] ?? 0) + 1
    refreshes[key] = count
    var entries: [TimelineEntry] = []
    var posts: [PostPatch] = []
    for index in 0..<8 {
      let postID = PostIdentity(postID: "\(key)-target-\(count)-\(index)")
      var post = PostPatch(id: postID)
      post.content = .value(
        .plain(
          TextDocument(
            rawText: "\(key.capitalized) context \(count)-\(index)",
            textRevision: "\(key)-\(count)-\(index)", indexUnit: .utf16)))
      posts.append(post)
      let label =
        key == "mentions"
        ? "Mention notification \(count)-\(index + 1)"
        : "All notification \(count)-\(index + 1)"
      let notification = TimelineNotification(
        id: "notif-\(key)-\(count)-\(index)",
        icon: key == "mentions" ? "mention_icon" : "heart_icon",
        message: TextDocument(
          rawText: label, textRevision: "n-\(key)-\(count)-\(index)", indexUnit: .utf16),
        targets: [.present(postID)],
        actors: nil,
        createdAt: Date(timeIntervalSince1970: 1_760_000_000 - Double(index * 60)),
        url: nil)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "notif-\(key)-\(count)-\(index)"),
          sortIndex: String(500 - index),
          content: .item(.notification(notification))))
    }
    var delta = EntityDelta()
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

/// One fixed page: a post, then one-person, grouped and system notifications, all unread.
private actor NotificationGridSource: TimelineDataSource {
  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    let query = ticket.binding.query
    var delta = EntityDelta()
    delta.users = (1...3).map { index in
      var user = UserPatch(id: UserIdentity(userID: "grid-user-\(index)"), fetchedAt: Date())
      user.name = .value("Grid Person \(index)")
      user.username = .value("grid_person_\(index)")
      return user
    }
    let postID = PostIdentity(postID: "grid-post")
    var post = PostPatch(id: postID)
    post.author = .value(UserIdentity(userID: "grid-user-1"))
    post.content = .value(
      .plain(TextDocument(rawText: "Grid post body.", textRevision: "grid", indexUnit: .utf16)))
    delta.posts = [post]
    func notification(_ id: String, icon: String?, actors: [Int], target: Bool, sort: String)
      -> TimelineEntry
    {
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: id), sortIndex: sort,
        content: .item(
          .notification(
            TimelineNotification(
              id: id, icon: icon,
              message: TextDocument(
                rawText: "Grid notification \(id)", textRevision: id, indexUnit: .utf16),
              targets: target ? [.present(postID)] : [],
              actors: actors.map { UserIdentity(userID: "grid-user-\($0)") },
              createdAt: Date(timeIntervalSince1970: 1_760_000_000),
              url: target ? nil : URL(string: "https://example.invalid/grid")))))
    }
    let entries = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "grid-post"), sortIndex: "500",
        content: .item(.post(.present(postID), repost: nil))),
      notification("grid-like", icon: "heart_icon", actors: [1], target: true, sort: "400"),
      notification(
        "grid-group", icon: "retweet_icon", actors: [1, 2, 3], target: true, sort: "300"),
      notification("grid-system", icon: "report_icon", actors: [], target: false, sort: "200"),
    ]
    let batch = NormalizedBatch(
      entities: delta,
      patch: TimelinePatch(
        query: query, direction: ticket.direction,
        instructions: [.clear, .add(entries), .markUnreadGreaterThan("0")]),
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

@MainActor @Observable private final class NotificationHarnessState {
  var tab = NotificationTab.all
  var dynamicType = DynamicTypeSize.large
  var pickerFrame = CGRect.zero
}

@Suite(.serialized) @MainActor struct ReadingLayoutRegressionAppTests {
  private let owner = AccountRef(id: AccountID(userID: "layout-reader"), sessionGeneration: 1)

  @Test(.timeLimit(.minutes(1)))
  func closingAccountDrawerDoesNotRefreshStaleHome() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = ControlledDetailSource(Array(repeating: .succeed([], EntityDelta()), count: 5))
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    // Make a finished response immediately eligible for refresh on a real return to the tab.
    let model = TimelinePageModel(refreshGate: TimelineRefreshGate(minimumAge: 0))
    let navigation = SceneNavigation()
    navigation.bind(owner)
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let exposure = TimelineExposureProbe.State()
    let host = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: QueryIdentity(account: owner.id, timeline: .home, sort: "ranked"),
          account: owner, reader: reader, images: RegressionImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          model: model
        )
        .overlay { TimelineExposureProbe(state: exposure) }
      }
      .modifier(
        TabSelectionScope(
          navigation: navigation, tab: .home, owner: owner, depth: 0,
          uncovered: true)
      )
      .environment(\.scenePhase, .active))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    func waitStage(_ label: String, _ condition: @escaping @MainActor @Sendable () -> Bool)
      async throws
    {
      do {
        try await nextNativeFrame()
        try await waitForNativeFrame(condition)
      } catch {
        let reads = await source.fetchCount
        Issue.record(
          """
          Timed out at \(label). Exposure \(String(describing: exposure.enabled)).
          Page \(model.phase), read activity \(model.sceneActive), fetch count \(reads).
          """)
        throw error
      }
    }

    try await waitStage("initial Home read") {
      model.state?.fetchedAt != nil && model.loadingDirections.isEmpty
    }
    let firstRefresh = try #require(model.state?.lastRefresh)
    let rendering = model.renderingID
    for cycle in 1...3 {
      navigation.presentDrawer()
      try await waitStage("open drawer \(cycle)") { exposure.enabled == false }
      #expect(model.sceneActive)
      navigation.dismissDrawer()
      try await waitStage("close drawer \(cycle)") { exposure.enabled == true }
      #expect(model.loadingDirections.isEmpty)
    }
    try #require(await source.fetchCount == 1)
    #expect(model.renderingID == rendering && model.state?.lastRefresh == firstRefresh)

    navigation.selectedTab = .search
    try await waitStage("switch away from Home") { !model.sceneActive }
    navigation.selectedTab = .home
    try await waitStage("refresh when switching back to Home") {
      model.state?.lastRefresh != firstRefresh && model.loadingDirections.isEmpty
    }
    #expect(await source.fetchCount == 2)
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [DynamicTypeSize.large, DynamicTypeSize.accessibility5]
  )
  func notificationsBothSegmentsRefreshWithoutFirstItemCoveredByTopBar(
    _ dynamicType: DynamicTypeSize
  ) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let source = PopulatedNotificationSource()
    let reader = TimelineReader(store: TimelineStore(), cache: cache, source: source)
    let allModel = TimelinePageModel()
    let mentionsModel = TimelinePageModel()
    let harness = NotificationHarnessState()
    harness.dynamicType = dynamicType

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: NotificationRefreshHarnessView(
        account: owner, reader: reader, allModel: allModel, mentionsModel: mentionsModel,
        state: harness))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      allModel.stop()
      mentionsModel.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    func findNavBar(in view: UIView) -> UINavigationBar? {
      if let bar = view as? UINavigationBar { return bar }
      return view.subviews.lazy.compactMap(findNavBar).first
    }
    func findScrollViews(in view: UIView) -> [UIScrollView] {
      let own = (view as? UIScrollView).map { [$0] } ?? []
      return own + view.subviews.flatMap(findScrollViews)
    }

    // 1. All segment loads populated data, refreshes, and keeps first item clear of top bar & picker.
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return allModel.rows.count == 8 && harness.pickerFrame.height >= 44
        && findNavBar(in: host.view) != nil
    }
    await allModel.refresh(showLatest: true)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return allModel.rows.first?.id.entryID == "notif-all-2-0"
    }
    let navBar = try #require(findNavBar(in: host.view))
    let navMaxY = navBar.convert(navBar.bounds, to: window).maxY
    let pickerMinY = harness.pickerFrame.minY
    let pickerMaxY = harness.pickerFrame.maxY
    #expect(pickerMinY >= navMaxY - 1, "Picker (\(pickerMinY)) overlapped nav bar (\(navMaxY))")
    let allCollection = try #require(
      findScrollViews(in: host.view).compactMap { $0 as? UICollectionView }.first {
        $0.bounds.height > 150
      })
    let allScrollTop = allCollection.convert(allCollection.bounds, to: window).minY
    let allEffectiveOffset = allCollection.contentOffset.y + allCollection.adjustedContentInset.top
    let allFirstAttr = try #require(
      allCollection.layoutAttributesForItem(at: IndexPath(item: 0, section: 0)))
    let allFirstVisibleMinY =
      allScrollTop + allCollection.adjustedContentInset.top + allFirstAttr.frame.minY
      - allEffectiveOffset
    #expect(
      allScrollTop >= pickerMaxY - 1,
      "All scroll view top (\(allScrollTop)) overlapped picker (\(pickerMaxY))")
    let allTopChrome = max(navMaxY, pickerMaxY)
    #expect(
      allFirstVisibleMinY >= allTopChrome - 1,
      "All first notification (\(allFirstVisibleMinY)) overlapped top chrome (\(allTopChrome))")
    #expect(
      allEffectiveOffset <= 1,
      "All first notification scrolled under top edge after refresh: offset=\(allEffectiveOffset)")
    #expect(await source.refreshCount(for: nil) >= 2)

    // 2. Mentions segment loads populated data, refreshes, and keeps first item clear of top bar & picker.
    harness.tab = .mentions
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return mentionsModel.rows.count == 8
    }
    await mentionsModel.refresh(showLatest: true)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return mentionsModel.rows.first?.id.entryID == "notif-mentions-2-0"
    }
    let mentionsPickerMaxY = harness.pickerFrame.maxY
    let mentionsNavMaxY = navBar.convert(navBar.bounds, to: window).maxY
    #expect(
      harness.pickerFrame.minY >= mentionsNavMaxY - 1,
      "Mentions picker (\(harness.pickerFrame.minY)) overlapped nav bar (\(mentionsNavMaxY))")
    let mentionsCollection = try #require(
      findScrollViews(in: host.view).compactMap { $0 as? UICollectionView }.first {
        $0.bounds.height > 150
      })
    let mentionsScrollTop = mentionsCollection.convert(mentionsCollection.bounds, to: window).minY
    let mentionsEffectiveOffset =
      mentionsCollection.contentOffset.y + mentionsCollection.adjustedContentInset.top
    let mentionsFirstAttr = try #require(
      mentionsCollection.layoutAttributesForItem(at: IndexPath(item: 0, section: 0)))
    let mentionsFirstVisibleMinY =
      mentionsScrollTop + mentionsCollection.adjustedContentInset.top + mentionsFirstAttr.frame.minY
      - mentionsEffectiveOffset
    #expect(
      mentionsScrollTop >= mentionsPickerMaxY - 1,
      "Mentions scroll view top (\(mentionsScrollTop)) overlapped picker (\(mentionsPickerMaxY))")
    let mentionsTopChrome = max(mentionsNavMaxY, mentionsPickerMaxY)
    #expect(
      mentionsFirstVisibleMinY >= mentionsTopChrome - 1,
      "Mentions first (\(mentionsFirstVisibleMinY)) overlapped top chrome (\(mentionsTopChrome))")
    #expect(
      mentionsEffectiveOffset <= 1,
      "Mentions first scrolled under top edge after refresh: offset=\(mentionsEffectiveOffset)")
    #expect(await source.refreshCount(for: "mentions") >= 2)
  }

  /// Notification rows use a post row's grid, so no line goes to an avatar alone: a one-person
  /// like with a line of context is as tall as its text, and a grouped row's other people sit
  /// beside its text without adding height. The row used to be 133 pt with its avatar on a line of its own. The horizontal grid is
  /// pinned by `testNotificationRowsSharePostRowGrid` in the UI tests, which can read frames.
  @Test(.timeLimit(.minutes(1)))
  func notificationRowsSpendNoLineOnTheAvatar() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: NotificationGridSource())
    let model = TimelinePageModel()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: QueryIdentity(account: owner.id, timeline: .notifications), account: owner,
          reader: reader, images: RegressionImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          model: model)
      }
      .environment(\.dynamicTypeSize, .large)
      .environment(\.scenePhase, .active))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }
    func findCollectionView(in view: UIView) -> UICollectionView? {
      if let cv = view as? UICollectionView, cv.bounds.height > 150 { return cv }
      return view.subviews.lazy.compactMap(findCollectionView).first
    }
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard model.rows.count == 4, let cv = findCollectionView(in: host.view) else { return false }
      return cv.numberOfSections > 0 && cv.numberOfItems(inSection: 0) == 4
        && (0..<4).allSatisfy {
          cv.layoutAttributesForItem(at: IndexPath(item: $0, section: 0)) != nil
        }
    }
    let cv = try #require(findCollectionView(in: host.view))
    let positions = try (0..<4).map {
      try #require(cv.layoutAttributesForItem(at: IndexPath(item: $0, section: 0))).frame.minY
    }
    let like = positions[2] - positions[1]
    let grouped = positions[3] - positions[2]
    // Title, context and date with the row's padding; the 40 pt avatar sits beside them.
    #expect(like > 60 && like < 90, "one-person like row is \(like) pt")
    #expect(abs(grouped - like) < 1, "grouped row \(grouped) pt vs one-person row \(like) pt")
  }

  @Test(.timeLimit(.minutes(1)))
  func preheatedReplyDetailKeepsFocalPositionThroughRecoverableFailureAndAncestorsOnRetry()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let focalID = PostIdentity(postID: "reply-focal-1")
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: focalID.postID)

    func makeEntry(_ entryID: String, postID: String, text: String, sort: String)
      -> (TimelineEntry, PostPatch)
    {
      let id = PostIdentity(postID: postID)
      var patch = PostPatch(id: id)
      patch.content = .value(
        .plain(TextDocument(rawText: text, textRevision: "rev-\(postID)", indexUnit: .utf16)))
      let entry = TimelineEntry(
        id: EntryIdentity(query: query, entryID: entryID), sortIndex: sort,
        content: .item(.post(.present(id), repost: nil)))
      return (entry, patch)
    }

    let (anc1, anc1Patch) = makeEntry(
      "tweet-anc-1", postID: "anc-1",
      text: String(repeating: "Ancestor one context line. ", count: 8), sort: "300")
    let (anc2, anc2Patch) = makeEntry(
      "tweet-anc-2", postID: "anc-2",
      text: String(repeating: "Ancestor two context line. ", count: 8), sort: "200")
    let (focalEntry, focalPatch) = makeEntry(
      "tweet-focal", postID: focalID.postID,
      text: "Focal reply body readable immediately from preheat.", sort: "100")
    var entries: [TimelineEntry] = [anc1, anc2, focalEntry]
    var patches: [PostPatch] = [anc1Patch, anc2Patch, focalPatch]
    for index in 1...12 {
      let (replyEntry, replyPatch) = makeEntry(
        "tweet-child-\(index)", postID: "child-\(index)",
        text: "Child reply \(index) below focal. " + String(repeating: "Context line. ", count: 4),
        sort: String(90 - index))
      entries.append(replyEntry)
      patches.append(replyPatch)
    }
    var delta = EntityDelta()
    delta.posts = patches

    let source = ControlledDetailSource([
      .suspendAndFail(URLError(.timedOut)),
      .succeed(entries, delta),
    ])
    let reader = TimelineReader(store: TimelineStore(), cache: cache, source: source)
    let preheat = PostDetailPreheatCoordinator()
    let focalRow = PostRowModel(
      id: focalID, owner: owner, revision: 1, author: nil,
      text: AttributedString("Focal reply body readable immediately from preheat."),
      createdAt: nil, counts: [:], media: [], quote: nil, repostedBy: nil, article: nil,
      available: true, replyTo: PostIdentity(postID: "anc-2"))
    preheat.preheat(
      focalRow, images: RegressionImages(),
      environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false))

    let model = TimelinePageModel()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: query, account: owner, reader: reader, images: RegressionImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          model: model
        )
        .navigationTitle("Post")
        .navigationBarTitleDisplayMode(.inline)
      }
      .transformEnvironment(\.readingServices) { $0.postDetailPreheat = preheat }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    func findScrollView(in view: UIView) -> UIScrollView? {
      if let scroll = view as? UIScrollView, scroll.bounds.height > 150 { return scroll }
      return view.subviews.lazy.compactMap(findScrollView).first
    }

    // Frame 0: preheated focal post is shown while initial refresh is suspended.
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.owns(query: query, account: owner) && model.loadingDirections.contains(.refresh)
    }
    let scrollBefore = try #require(findScrollView(in: host.view))
    let collectionBefore = try #require(scrollBefore as? UICollectionView)
    let initialOffset = scrollBefore.contentOffset.y + scrollBefore.adjustedContentInset.top
    #expect(abs(initialOffset) <= 1)

    // Deliver recoverable transport failure: preheated focal post stays, scroll position does not shift.
    await source.release()
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      if case .failed(.transport) = model.state?.loads[.refresh] { return true }
      return false
    }
    let afterFailureOffset = scrollBefore.contentOffset.y + scrollBefore.adjustedContentInset.top
    #expect(abs(afterFailureOffset - initialOffset) <= 1)

    // In-place retry succeeds with 2 ancestors inserted above focal: scroll moves down to keep focal in place!
    model.load(.refresh)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.rows.prefix(3).map(\.id.entryID) == [
        "tweet-anc-1", "tweet-anc-2", "tweet-focal",
      ] && (scrollBefore.contentOffset.y + scrollBefore.adjustedContentInset.top) > 100
    }
    let afterRetryOffset = scrollBefore.contentOffset.y + scrollBefore.adjustedContentInset.top
    #expect(
      afterRetryOffset > 100,
      "Expected ancestors above focal to be scrolled above viewport; offset=\(afterRetryOffset)")
    #expect(model.state?.viewport?.entryID == "tweet-focal")
    // Verify focal post sits near the top of the visible scroll viewport using UIKit layout
    // attributes (not pushed down by ancestors).
    let focalAttr = try #require(
      collectionBefore.layoutAttributesForItem(at: IndexPath(item: 2, section: 0)))
    #expect(abs(afterRetryOffset - focalAttr.frame.minY) <= 1.0)
  }

  @Test(.timeLimit(.minutes(1)))
  func nearBottomLongPostExpansionAndConfirmedLikePreserveTopAnchorAndOrder() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let homeQuery = QueryIdentity(account: owner.id, timeline: .home, sort: "ranked")
    let store = TimelineStore()

    var entries: [TimelineEntry] = []
    var posts: [PostPatch] = []
    var postViewers: [PostViewerPatch] = []
    for index in 0..<18 {
      let id = PostIdentity(postID: "home-long-\(index)")
      var patch = PostPatch(id: id)
      let text =
        index == 4
        ? "Long home post 4.\n"
          + (1...14).map { "Extra collapsible line \($0) for home stability." }.joined(
            separator: "\n")
        : "Short home post \(index)."
      patch.content = .value(
        .plain(TextDocument(rawText: text, textRevision: "hl-\(index)", indexUnit: .utf16)))
      patch.counts[.likes] = .value(10 + index)
      posts.append(patch)
      postViewers.append(
        PostViewerPatch(account: owner.id, post: id, fields: [.liked: .value(false)]))
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: homeQuery, entryID: "entry-\(index)"),
          sortIndex: String(500 - index),
          content: .item(.post(.present(id), repost: nil))))
    }
    var delta = EntityDelta()
    delta.posts = posts
    delta.postViewers = postViewers
    let source = ControlledDetailSource([.succeed(entries, delta)])
    let reader = TimelineReader(store: store, cache: cache, source: source)
    let model = TimelinePageModel()
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: homeQuery, account: owner, reader: reader, images: RegressionImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          model: model
        )
        .navigationTitle("Home")
        .navigationBarTitleDisplayMode(.inline)
      }
      .transformEnvironment(\.readingServices) { $0.preferences = preferences }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    func findScrollView(in view: UIView) -> UIScrollView? {
      if let scroll = view as? UIScrollView, scroll.bounds.height > 150 { return scroll }
      return view.subviews.lazy.compactMap(findScrollView).first
    }
    func findControl(in view: UIView, id: String) -> BoundedPostControl? {
      if let control = view as? BoundedPostControl, control.accessibilityIdentifier == id {
        return control
      }
      return view.subviews.lazy.compactMap { findControl(in: $0, id: id) }.first
    }

    func waitStage(
      _ label: @autoclosure () -> String, _ condition: @escaping @MainActor () -> Bool
    ) async throws {
      do {
        try await waitForNativeFrame(condition)
      } catch {
        Issue.record("Timed out at stage: \(label())")
        throw error
      }
    }

    let rootView: UIView = try #require(host.view)
    try await waitStage("initial rows (count=\(model.rows.count))") {
      rootView.layoutIfNeeded()
      return model.rows.count == 18 && findScrollView(in: rootView) != nil
    }
    let scroll = try #require(findScrollView(in: rootView))
    // Scroll mid-feed so entry-4 sits near the bottom of the viewport with a non-zero top offset.
    let targetOffsetY = -scroll.adjustedContentInset.top + 120
    scroll.setContentOffset(CGPoint(x: 0, y: targetOffsetY), animated: false)
    try await waitStage("post-expand control visible") {
      rootView.layoutIfNeeded()
      return findControl(in: rootView, id: "post-expand") != nil
    }
    let beforeOrder = model.rows.map(\.id.entryID)
    let beforeOffset = scroll.contentOffset.y + scroll.adjustedContentInset.top
    let beforeAnchor = model.currentViewport

    // Expand the near-bottom long post (index 4) and confirm height grows without moving top anchor.
    let expandButton = try #require(findControl(in: rootView, id: "post-expand"))
    #expect(expandButton.bounds.height >= 44)
    let beforeExpandMinY = expandButton.convert(expandButton.bounds, to: scroll).minY
    expandButton.sendActions(for: .touchUpInside)
    let showLessTitle = String(localized: "Show less")
    try await waitStage("post expanded") {
      rootView.layoutIfNeeded()
      guard let button = findControl(in: rootView, id: "post-expand") else { return false }
      let expandedMinY = button.convert(button.bounds, to: scroll).minY
      return button.currentTitle == showLessTitle && expandedMinY > beforeExpandMinY + 40
    }
    let afterExpandOffset = scroll.contentOffset.y + scroll.adjustedContentInset.top
    #expect(abs(afterExpandOffset - beforeOffset) <= 1)
    #expect(model.currentViewport?.entryID == beforeAnchor?.entryID)

    // Confirm a like on the near-bottom long post (index 4) and verify order + offset do not shift.
    _ = try await store.confirmPostInteraction(
      .like, value: true, outcome: .applied, post: PostIdentity(postID: "home-long-4"),
      account: owner)
    try await waitStage("confirmed like") {
      host.view.layoutIfNeeded()
      if case .post(let updated) = model.rows[4].children.first?.content {
        return updated.viewer[.liked] == true && updated.counts[.likes] == 15
      }
      return false
    }
    let afterOffset = scroll.contentOffset.y + scroll.adjustedContentInset.top
    #expect(model.rows.map(\.id.entryID) == beforeOrder)
    #expect(model.currentViewport?.entryID == beforeAnchor?.entryID)
    #expect(abs(afterOffset - beforeOffset) <= 1)
  }

  /// Rotating a detail page from landscape back to portrait at the largest accessibility text
  /// size must immediately re-measure the visible focal cell to its taller portrait height rather
  /// than keeping the shorter landscape fallback height until a later overlay or reconfigure pass.
  @Test(.timeLimit(.minutes(1)))
  func focalDetailReMeasuresHeightAfterLandscapeToPortraitResize() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let focalID = PostIdentity(postID: "rot-focal")
    let authorID = UserIdentity(userID: "rot-author")
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: focalID.postID)

    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Roost Synthetic")
    author.username = .value("roost_synthetic")

    var post = PostPatch(id: focalID)
    post.author = .value(authorID)
    post.createdAt = .value(Date(timeIntervalSince1970: 1_760_000_000))
    post.content = .value(
      .plain(
        TextDocument(
          rawText: "A synthetic post with a photo, a GIF and a video.",
          textRevision: "rot-v1", indexUnit: .utf16)))
    post.media = .value([
      Media(
        id: .remote("rot-photo"), kind: .image,
        previewURL: URL(string: "https://example.invalid/rot-photo.jpg"),
        alt: "Synthetic photo", width: 1600, height: 1200, durationMilliseconds: nil, variants: []),
      Media(
        id: .remote("rot-gif"), kind: .animatedGIF,
        previewURL: URL(string: "https://example.invalid/rot-gif.jpg"),
        alt: "Synthetic GIF", width: 1600, height: 1200, durationMilliseconds: nil, variants: []),
      Media(
        id: .remote("rot-video"), kind: .video,
        previewURL: URL(string: "https://example.invalid/rot-video.jpg"),
        alt: "Synthetic video", width: 1600, height: 1200, durationMilliseconds: 4_000, variants: []
      ),
    ])

    var delta = EntityDelta()
    delta.users = [author]
    delta.posts = [post]
    let entry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "entry-rot-focal"),
      sortIndex: "100",
      content: .item(.post(.present(focalID), repost: nil)))
    let source = ControlledDetailSource([.succeed([entry], delta)])
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    let state = RotationDetailHarnessState()

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 440, height: 956)
    let host = UIHostingController(
      rootView: RotationDetailHarnessView(
        query: query, account: owner, reader: reader, model: model, state: state))
    host.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKeyAndVisible()
    }

    func findController(in vc: UIViewController) -> TimelineCollectionViewController? {
      if let found = vc as? TimelineCollectionViewController { return found }
      for child in vc.children {
        if let found = findController(in: child) { return found }
      }
      return nil
    }

    func focalCell(in controller: TimelineCollectionViewController) -> TimelineHostedCollectionCell?
    {
      controller.collectionView.visibleCells
        .compactMap { $0 as? TimelineHostedCollectionCell }
        .first { $0.hostedItemID?.renderingIdentity != nil }
    }

    func settleLayout() async throws {
      for _ in 0..<4 {
        try await Task.sleep(for: .milliseconds(30))
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
      }
    }

    let deadline = ContinuousClock.now + .seconds(10)
    while ContinuousClock.now < deadline {
      host.view.layoutIfNeeded()
      if let controller = findController(in: host),
        let cell = focalCell(in: controller),
        let itemID = cell.hostedItemID,
        controller.layout.heightCache.isMeasured(itemID),
        abs(controller.collectionView.bounds.width - 440) < 2,
        cell.frame.height > 400
      {
        break
      }
      try await Task.sleep(for: .milliseconds(25))
    }

    let controller = try #require(findController(in: host))
    let initialCell = try #require(focalCell(in: controller))
    let focalItemID = try #require(initialCell.hostedItemID)
    try await settleLayout()
    let initialPortraitHeight = initialCell.frame.height
    #expect(controller.layout.heightCache.isMeasured(focalItemID))
    #expect(initialPortraitHeight > 400)

    // Rotate / resize to landscape via UIKit window bounds change (matching device rotation
    // without mutating unrelated SwiftUI state).
    window.frame = CGRect(x: 0, y: 0, width: 956, height: 440)
    host.traitOverrides.verticalSizeClass = .compact
    host.view.setNeedsLayout()
    host.view.layoutIfNeeded()
    try await settleLayout()
    #expect(abs(controller.collectionView.bounds.width - 956) < 2)
    let landscapeHeight = try #require(focalCell(in: controller)?.frame.height)
    #expect(controller.layout.heightCache.isMeasured(focalItemID))

    // Scroll down in landscape before rotating back, matching user browsing and UI test flow.
    controller.collectionView.setContentOffset(
      CGPoint(x: 0, y: max(0, -controller.collectionView.adjustedContentInset.top + 180)),
      animated: false)
    try await settleLayout()

    // Rotate / resize back to portrait in two steps matching UIKit rotation: bounds narrow first
    // while `verticalSizeClass` is still `.compact`, then `verticalSizeClass` updates to
    // `.regular`. The visible focal cell must re-measure to its full portrait height on the trait
    // update without waiting for a later overlay/reconfigure pass.
    window.frame = CGRect(x: 0, y: 0, width: 440, height: 956)
    host.view.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(80))
    let compactNarrowHeight = try #require(focalCell(in: controller)?.frame.height)
    #expect(controller.layout.heightCache.isMeasured(focalItemID))
    #expect(compactNarrowHeight < initialPortraitHeight - 40)
    #expect(abs(controller.collectionView.bounds.width - 440) < 2)

    host.traitOverrides.verticalSizeClass = .regular
    try await Task.sleep(for: .milliseconds(120))
    let restoredPortraitHeight = try #require(focalCell(in: controller)?.frame.height)
    #expect(controller.layout.heightCache.isMeasured(focalItemID))
    #expect(
      abs(restoredPortraitHeight - initialPortraitHeight) < 8,
      "Expected portrait height \(initialPortraitHeight) after rotating back from landscape (\(landscapeHeight)), got \(restoredPortraitHeight)"
    )

    // Even if a mid-transition layout pass cached a stale height for the same portrait layout key,
    // post-transition reconciliation must restore the full measured portrait height immediately.
    if let indexPath = controller.dataSource.indexPath(for: focalItemID),
      let original = controller.layout.layoutAttributesForItem(at: indexPath),
      let stale = original.copy() as? UICollectionViewLayoutAttributes
    {
      stale.size.height = landscapeHeight
      let ctx = controller.layout.invalidationContext(
        forPreferredLayoutAttributes: stale, withOriginalAttributes: original)
      controller.layout.invalidateLayout(with: ctx)
      controller.collectionView.layoutIfNeeded()
      #expect(abs((focalCell(in: controller)?.frame.height ?? 0) - landscapeHeight) < 8)
    }
    controller.reconcileVisibleCellsAfterSizeTransition()
    try await settleLayout()
    let reconciledPortraitHeight = try #require(focalCell(in: controller)?.frame.height)
    #expect(controller.layout.heightCache.isMeasured(focalItemID))
    #expect(
      abs(reconciledPortraitHeight - initialPortraitHeight) < 8,
      "Post-transition reconcile expected \(initialPortraitHeight), got \(reconciledPortraitHeight)"
    )

    // Triggering a later overlay presentation/dismissal must not cause a delayed height jump.
    state.overlayPresented = true
    try await settleLayout()
    state.overlayPresented = false
    try await settleLayout()
    let afterOverlayHeight = try #require(focalCell(in: controller)?.frame.height)
    #expect(
      abs(afterOverlayHeight - restoredPortraitHeight) < 4,
      "Delayed height jump after overlay toggle: \(restoredPortraitHeight) -> \(afterOverlayHeight)"
    )
  }
}

@MainActor @Observable private final class RotationDetailHarnessState {
  var overlayPresented = false
}

private struct RotationDetailHarnessView: View {
  let query: QueryIdentity
  let account: AccountRef
  let reader: TimelineReader
  let model: TimelinePageModel
  let state: RotationDetailHarnessState

  var body: some View {
    NavigationStack {
      TimelinePageView(
        query: query, account: account, reader: reader, images: RegressionImages(),
        environment: MediaEnvironment(
          isExpensive: false, isConstrained: false, isLowPower: false),
        model: model
      )
      .navigationTitle("Post")
      .navigationBarTitleDisplayMode(.inline)
    }
    .environment(\.dynamicTypeSize, .accessibility5)
    .environment(\.scenePhase, .active)
    .environment(\.timelinePageVisible, true)
    .environment(\.timelineOverlayPresented, state.overlayPresented)
  }
}

private struct TimelineExposureProbe: View {
  @MainActor final class State {
    var enabled: Bool?
  }
  @Environment(\.timelineExposureEnabled) private var enabled
  let state: State

  var body: some View {
    Color.clear.allowsHitTesting(false)
      .onChange(of: enabled, initial: true) { state.enabled = enabled }
  }
}

private struct NotificationRefreshHarnessView: View {
  let account: AccountRef
  let reader: TimelineReader
  let allModel: TimelinePageModel
  let mentionsModel: TimelinePageModel
  let state: NotificationHarnessState

  var body: some View {
    NavigationStack {
      VStack(spacing: 0) {
        Picker("Notifications", selection: Binding(get: { state.tab }, set: { state.tab = $0 })) {
          Text("All").tag(NotificationTab.all)
          Text("Mentions").tag(NotificationTab.mentions)
        }
        .categoryPickerStyle().frame(minHeight: 44).padding(.vertical, 8).readingColumn()
        .accessibilityIdentifier("notification-tabs")
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) {
          state.pickerFrame = $0
        }
        TimelinePageView(
          query: QueryIdentity(
            account: account.id, timeline: .notifications, child: state.tab.queryChild),
          account: account, reader: reader, images: RegressionImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          model: state.tab == .all ? allModel : mentionsModel
        )
        .id(state.tab)
      }
      .topBarScrollEdge(state.dynamicType.isAccessibilitySize)
      .navigationTitle("Notifications")
      .navigationBarTitleDisplayMode(.inline)
    }
    .environment(\.dynamicTypeSize, state.dynamicType)
    .environment(\.scenePhase, .active)
    .environment(\.timelinePageVisible, true)
  }
}
