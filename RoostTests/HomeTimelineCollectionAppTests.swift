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

private actor HomeTestImages: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) throws -> LoadedImage { throw ImageLoadError.unavailable }
}

private actor HomeTestHistoryStore: ReadingHistoryStoring {
  func entries(_ posts: [PostIdentity], owner: AccountRef, now: Date) async throws
    -> [ReadingHistoryEntry]
  { [] }
  func read(
    owner: AccountRef, query: ReadingHistoryQuery, cursor: ReadingHistoryCursor?, limit: Int,
    now: Date
  ) async throws -> ReadingHistoryPage {
    ReadingHistoryPage(entries: [], next: nil, retentionDays: 30, unreadableCount: 0)
  }
  func delete(_ post: PostIdentity?, owner: AccountRef, now: Date) async throws {}
  func setRetention(days: Int, owner: AccountRef, now: Date) async throws {}
  func ticket(owner: AccountRef, startedAt: Date) async throws -> ReadingHistoryTicket? { nil }
  func updateStatuses(_ states: [PostIdentity: ReadingHistoryStatus], owner: AccountRef)
    async throws
  {}
}

private actor HomeCountingSeenStore: SeenStoring {
  let readingHistoryStore: any ReadingHistoryStoring = HomeTestHistoryStore()
  private var observedEntriesByQuery: [QueryIdentity: [String]] = [:]
  private var nextOrder: Int64 = 1

  func observe(_ batch: [SeenHistoryObservation]) async throws -> [SeenReceipt] {
    var receipts: [SeenReceipt] = []
    for item in batch {
      observedEntriesByQuery[item.event.occurrence.entry.query, default: []].append(
        item.event.occurrence.entry.entryID)
      receipts.append(
        SeenReceipt(observationID: item.event.id, observationOrder: nextOrder, duplicate: false))
      nextOrder += 1
    }
    return receipts
  }

  func count(for query: QueryIdentity) -> Int {
    observedEntriesByQuery[query]?.count ?? 0
  }

  func reset() {
    observedEntriesByQuery.removeAll()
  }
}

private actor HomeScriptedSource: TimelineDataSource {
  private let handler: @Sendable (TimelineLoadTicket) async throws -> TimelineReadDelivery
  private var countsByQuery: [QueryIdentity: Int] = [:]

  init(_ handler: @escaping @Sendable (TimelineLoadTicket) async throws -> TimelineReadDelivery) {
    self.handler = handler
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    countsByQuery[ticket.binding.query, default: 0] += 1
    return try await handler(ticket)
  }

  func fetchCount(for query: QueryIdentity) -> Int {
    countsByQuery[query] ?? 0
  }

  func validate(_ lease: RequestLease) {}
  func release(_ lease: RequestLease) {}
}

private actor HomeInMemoryPreferenceStore: PreferenceStoring {
  private var deviceValues: [RoostDomain.PreferenceKey: String] = [
    .collapseLongPosts: "on",
    .homeChrome: HomeChrome.titleAndTabs.rawValue,
    .homeReselection: HomeReselection.topThenRefresh.rawValue,
  ]
  private var accountValues: [AccountID: [RoostDomain.PreferenceKey: String]] = [:]
  private let failAccountRead: Bool

  init(failAccountRead: Bool = false) {
    self.failAccountRead = failAccountRead
  }

  func synchronize(_ owner: AccountRef) async {}

  func read(_ scope: PreferenceScope, owner: AccountRef?) async throws -> PreferenceSnapshot {
    switch scope {
    case .device:
      return PreferenceSnapshot(scope: .device, values: deviceValues, issues: [])
    case .account(let id):
      if failAccountRead {
        throw PreferenceError.unsupportedVersion
      }
      return PreferenceSnapshot(scope: .account(id), values: accountValues[id] ?? [:], issues: [])
    }
  }

  func write(
    _ value: String, key: RoostDomain.PreferenceKey, scope: PreferenceScope, owner: AccountRef?
  ) async throws -> PreferenceSnapshot {
    switch scope {
    case .device:
      deviceValues[key] = value
      return PreferenceSnapshot(scope: .device, values: deviceValues, issues: [])
    case .account(let id):
      if failAccountRead {
        throw PreferenceError.unsupportedVersion
      }
      var current = accountValues[id] ?? [:]
      current[key] = value
      accountValues[id] = current
      return PreferenceSnapshot(scope: .account(id), values: current, issues: [])
    }
  }
}

private func makeHomeDelivery(
  ticket: TimelineLoadTicket,
  entries: [TimelineEntry],
  delta: EntityDelta,
  clear: Bool = true
) -> TimelineReadDelivery {
  let instructions: [TimelineInstruction] = clear ? [.clear, .add(entries)] : [.add(entries)]
  let batch = NormalizedBatch(
    entities: delta,
    patch: TimelinePatch(
      query: ticket.binding.query, direction: ticket.direction, instructions: instructions),
    issues: [])
  let lease = RequestLease(
    credential: CredentialRef(
      account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
    queryGeneration: ticket.generation)
  return TimelineReadDelivery(batch: batch, lease: lease, receivedAt: Date())
}

private func makePostEntries(
  query: QueryIdentity,
  prefix: String,
  count: Int,
  baseSort: Int = 1000,
  longIndex: Int? = nil,
  repostIndices: Set<Int> = []
) -> ([TimelineEntry], EntityDelta) {
  var entries: [TimelineEntry] = []
  var posts: [PostPatch] = []
  var users: [UserPatch] = []

  let authorID = UserIdentity(userID: "\(prefix)-author")
  var author = UserPatch(id: authorID, fetchedAt: Date())
  author.name = .value("\(prefix.capitalized) Author")
  author.username = .value("\(prefix)_author")
  users.append(author)

  for index in 0..<count {
    let postID = PostIdentity(postID: "\(prefix)-post-\(index)")
    var post = PostPatch(id: postID)
    post.author = .value(authorID)
    let text: String
    if index == longIndex {
      text =
        "\(prefix) long post \(index).\n"
        + (1...16).map { "Expandable line \($0) for Home layout stability." }.joined(
          separator: "\n")
    } else {
      text =
        "\(prefix) post \(index) body line one.\nSecond line of content for \(prefix) #\(index)."
    }
    post.content = .value(
      .plain(TextDocument(rawText: text, textRevision: "\(prefix)-\(index)", indexUnit: .utf16)))
    post.counts[.likes] = .value(10 + index)
    posts.append(post)

    let repost: RepostContext? =
      repostIndices.contains(index)
      ? RepostContext(
        outerPost: postID,
        actor: authorID,
        original: .present(postID))
      : nil
    entries.append(
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "\(prefix)-entry-\(index)"),
        sortIndex: String(baseSort - index),
        content: .item(.post(.present(postID), repost: repost))))
  }
  var delta = EntityDelta()
  delta.users = users
  delta.posts = posts
  return (entries, delta)
}

@MainActor @Observable private final class HomeHarnessState {
  var account: AccountRef
  var pinned: [PinnedTimelineItem] = []
  var dynamicType: DynamicTypeSize = .large
  var reduceMotion = false
  var retentionLimit = HomeSegmentRetentionPolicy.defaultLimit
  var chrome: ReadingChromeCoordinator

  init(account: AccountRef) {
    self.account = account
    self.chrome = ReadingChromeCoordinator(owner: account)
  }
}

private struct HomeShellHarnessView: View {
  let state: HomeHarnessState
  let reader: TimelineReader
  let preferences: PreferencesModel
  let navigation: SceneNavigation
  let seen: (any SeenStoring)?
  let feedback: TimelineFeedbackModel?

  var body: some View {
    TabView(
      selection: Binding(
        get: { navigation.selectedTab },
        set: { navigation.reselect($0) })
    ) {
      Tab("Home", systemImage: "house", value: AppTab.home) {
        NavigationStack {
          HomeTimelinePage(
            account: state.account,
            reader: reader,
            images: HomeTestImages(),
            mediaEnvironment: MediaEnvironment(
              isExpensive: false, isConstrained: false, isLowPower: false),
            seen: seen,
            preferences: preferences,
            pinned: state.pinned,
            navigation: navigation,
            retentionLimit: state.retentionLimit,
            manage: {}
          )
          .navigationTitle("Home")
          .navigationBarTitleDisplayMode(.inline)
          .modifier(ReadingNavigationBarVisibility(owner: state.account, tab: .home))
        }
        .modifier(
          TabSelectionScope(
            navigation: navigation, tab: .home, owner: state.account, depth: 0, uncovered: true)
        )
        .environment(\.readingKeyboardTab, .home)
        .environment(\.readingKeyboardDepth, 0)
      }
      Tab("Search", systemImage: "magnifyingglass", value: AppTab.search) {
        Text("Search")
      }
    }
    .transformEnvironment(\.readingServices) {
      $0.preferences = preferences
      $0.readingChromeCoordinator = state.chrome
    }
    .transformEnvironment(\.postActions) {
      $0.timelineFeedback = feedback
    }
    .environment(\.dynamicTypeSize, state.dynamicType)
    .environment(\.scenePhase, .active)
  }
}

@Suite(.serialized) @MainActor struct HomeTimelineCollectionAppTests {
  private let owner = AccountRef(id: AccountID(userID: "home-ui-reader"), sessionGeneration: 1)

  private func makePreferences(
    owner: AccountRef, failingAccountRead: Bool = false
  ) async throws -> PreferencesModel {
    let store = HomeInMemoryPreferenceStore(failAccountRead: failingAccountRead)
    let preferences = PreferencesModel(store: store)
    await preferences.loadDevice()
    preferences.select(owner)
    try await waitForNativeFrame {
      preferences.account == owner && preferences.accountState != .loading
    }
    return preferences
  }

  private func makeWindow(rootViewController: UIViewController) throws -> (UIWindow, UIWindow?) {
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 430, height: 932)
    window.rootViewController = rootViewController
    window.makeKeyAndVisible()
    return (window, previous)
  }

  private func tearDown(_ window: UIWindow, restoring previous: UIWindow?) {
    window.isHidden = true
    window.rootViewController = nil
    previous?.makeKey()
  }

  private func findAllCollectionViews(in view: UIView) -> [UICollectionView] {
    let own = (view as? UICollectionView).map { [$0] } ?? []
    return own + view.subviews.flatMap(findAllCollectionViews)
  }

  private func findActiveTimelineCollectionView(in view: UIView) -> UICollectionView? {
    findAllCollectionViews(in: view).first {
      !$0.isHidden && $0.superview != nil && $0.accessibilityIdentifier == "timeline-page"
    }
  }

  private func findAccessibleTimelineCollectionViews(in view: UIView) -> [UICollectionView] {
    findAllCollectionViews(in: view).filter { cv in
      guard !cv.isHidden, !cv.accessibilityElementsHidden, cv.superview != nil,
        cv.accessibilityIdentifier == "timeline-page"
      else { return false }
      var ancestor: UIView? = cv.superview
      while let current = ancestor {
        if current.isHidden || current.accessibilityElementsHidden { return false }
        ancestor = current.superview
      }
      return true
    }
  }

  private func findController(for cv: UICollectionView) -> TimelineCollectionViewController? {
    var responder: UIResponder? = cv.next
    while let current = responder {
      if let controller = current as? TimelineCollectionViewController { return controller }
      responder = current.next
    }
    return nil
  }

  private func findEdgeInteraction(in view: UIView) -> (
    view: UIView, interaction: UIScrollEdgeElementContainerInteraction
  )? {
    for interaction in view.interactions {
      if let edge = interaction as? UIScrollEdgeElementContainerInteraction {
        return (view, edge)
      }
    }
    for subview in view.subviews {
      if let found = findEdgeInteraction(in: subview) { return found }
    }
    return nil
  }

  private func findAccessibilityFrame(withID id: String, in view: UIView) -> CGRect? {
    if view.accessibilityIdentifier == id {
      return view.convert(view.bounds, to: nil)
    }
    if let elements = view.accessibilityElements {
      for element in elements {
        if let found = findAccessibilityFrame(withID: id, inElement: element) {
          return found
        }
      }
    }
    let count = view.accessibilityElementCount()
    if count != NSNotFound, count > 0 {
      for index in 0..<count {
        if let element = view.accessibilityElement(at: index),
          let found = findAccessibilityFrame(withID: id, inElement: element)
        {
          return found
        }
      }
    }
    for subview in view.subviews {
      if let found = findAccessibilityFrame(withID: id, in: subview) { return found }
    }
    return nil
  }

  private func findAccessibilityFrame(withID id: String, inElement element: Any) -> CGRect? {
    if let ident = element as? any UIAccessibilityIdentification,
      ident.accessibilityIdentifier == id,
      let object = element as? NSObject
    {
      let frame = object.accessibilityFrame
      if frame.width > 0, frame.height > 0 { return frame }
    }
    if let view = element as? UIView {
      return findAccessibilityFrame(withID: id, in: view)
    }
    if let object = element as? NSObject {
      if let children = object.accessibilityElements {
        for child in children {
          if let found = findAccessibilityFrame(withID: id, inElement: child) { return found }
        }
      }
      let count = object.accessibilityElementCount()
      if count != NSNotFound, count > 0 {
        for index in 0..<count {
          if let child = object.accessibilityElement(at: index),
            let found = findAccessibilityFrame(withID: id, inElement: child)
          {
            return found
          }
        }
      }
    }
    return nil
  }

  private func findNavBar(in view: UIView) -> UINavigationBar? {
    if let bar = view as? UINavigationBar { return bar }
    return view.subviews.lazy.compactMap(findNavBar).first
  }

  private func findTabBar(in view: UIView) -> UITabBar? {
    if let bar = view as? UITabBar { return bar }
    return view.subviews.lazy.compactMap(findTabBar).first
  }

  private func findControl(in view: UIView, id: String) -> BoundedPostControl? {
    if let control = view as? BoundedPostControl, control.accessibilityIdentifier == id {
      return control
    }
    return view.subviews.lazy.compactMap { findControl(in: $0, id: id) }.first
  }

  private func scrollThroughReadingChrome(
    cv: UICollectionView, controller: TimelineCollectionViewController, deltaY: CGFloat
  ) {
    controller.scrollViewWillBeginDragging(cv)
    let steps = 8
    let startY = cv.contentOffset.y
    for step in 1...steps {
      let y = startY + deltaY * CGFloat(step) / CGFloat(steps)
      cv.setContentOffset(CGPoint(x: 0, y: y), animated: false)
      controller.scrollViewDidScroll(cv)
    }
    controller.scrollViewDidEndDragging(cv, willDecelerate: false)
  }

  // MARK: - 1. Strip geometry, Dynamic Type height change, hard scroll edge, edge interaction switch

  @Test(.timeLimit(.minutes(1)))
  func homeStripAlignsFirstRowHardEdgeAndRebindsEdgeInteractionOnSegmentSwitch() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let source = HomeScriptedSource { ticket in
      let prefix = ticket.binding.query.sort == "latest" ? "following" : "foryou"
      let (entries, delta) = makePostEntries(query: ticket.binding.query, prefix: prefix, count: 24)
      return makeHomeDelivery(ticket: ticket, entries: entries, delta: delta)
    }
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let preferences = try await makePreferences(owner: owner)
    let navigation = SceneNavigation()
    navigation.bind(owner)
    let state = HomeHarnessState(account: owner)

    let host = UIHostingController(
      rootView: HomeShellHarnessView(
        state: state, reader: reader, preferences: preferences, navigation: navigation,
        seen: nil, feedback: nil))
    let (window, previous) = try makeWindow(rootViewController: host)
    defer { tearDown(window, restoring: previous) }

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard let cv = self.findActiveTimelineCollectionView(in: host.view),
        let edge = self.findEdgeInteraction(in: host.view)
      else { return false }
      return cv.numberOfItems(inSection: 0) == 24 && cv.visibleCells.count > 0
        && edge.view.frame.height >= 44 && edge.interaction.scrollView === cv
    }
    try await nextNativeFrame()

    let forYouCV = try #require(findActiveTimelineCollectionView(in: host.view))
    let edgeBefore = try #require(findEdgeInteraction(in: host.view))
    let stripMaxY = edgeBefore.view.convert(edgeBefore.view.bounds, to: window).maxY
    let firstCell = try #require(forYouCV.cellForItem(at: IndexPath(item: 0, section: 0)))
    let firstMinY = firstCell.convert(firstCell.bounds, to: window).minY

    // First row flush under strip (not covered, no gap) and top edge is hard.
    #expect(abs(firstMinY - stripMaxY) <= 2.0, "firstMinY=\(firstMinY) stripMaxY=\(stripMaxY)")
    #expect(forYouCV.topEdgeEffect.style === UIScrollEdgeEffect.Style.hard)
    #expect(edgeBefore.interaction.edge == .top)
    #expect(edgeBefore.interaction.scrollView === forYouCV)

    // Switch to Accessibility Dynamic Type -> strip switches to menu and grows taller;
    // first row must remain flush under the taller strip.
    state.dynamicType = .accessibility3
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard let edge = self.findEdgeInteraction(in: host.view) else { return false }
      let nextMaxY = edge.view.convert(edge.view.bounds, to: window).maxY
      guard let cell = forYouCV.cellForItem(at: IndexPath(item: 0, section: 0)) else {
        return false
      }
      let nextFirstMinY = cell.convert(cell.bounds, to: window).minY
      return abs(nextFirstMinY - nextMaxY) <= 2.0
    }
    let edgeAccessible = try #require(findEdgeInteraction(in: host.view))
    let accessibleStripMaxY = edgeAccessible.view.convert(edgeAccessible.view.bounds, to: window)
      .maxY
    let accessibleFirstCell = try #require(forYouCV.cellForItem(at: IndexPath(item: 0, section: 0)))
    let accessibleFirstMinY = accessibleFirstCell.convert(accessibleFirstCell.bounds, to: window)
      .minY
    #expect(abs(accessibleFirstMinY - accessibleStripMaxY) <= 2.0)

    // Switch back to regular Dynamic Type and switch segment to Following ->
    // edge interaction must now point to Following's collectionView, with only 1 active CV.
    state.dynamicType = .large
    preferences.set(.homeSort, value: HomeTimelineSort.latest.rawValue, owner: owner)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard let activeCV = self.findActiveTimelineCollectionView(in: host.view),
        let edge = self.findEdgeInteraction(in: host.view)
      else { return false }
      return activeCV !== forYouCV && activeCV.numberOfItems(inSection: 0) == 24
        && edge.interaction.scrollView === activeCV
    }
    let followingCV = try #require(findActiveTimelineCollectionView(in: host.view))
    let edgeAfterSwitch = try #require(findEdgeInteraction(in: host.view))
    #expect(followingCV !== forYouCV)
    #expect(followingCV.topEdgeEffect.style === UIScrollEdgeEffect.Style.hard)
    #expect(edgeAfterSwitch.interaction.scrollView === followingCV)
    #expect(findAccessibleTimelineCollectionViews(in: host.view).count == 1)
  }

  // MARK: - 2. Segment switching instant preservation, hidden silence, and LRU eviction recovery

  @Test(.timeLimit(.minutes(1)))
  func segmentSwitchPreservesPositionSilentlyAndEvictedSegmentRestoresBeforeFirstFrame()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let seenStore = HomeCountingSeenStore()
    let source = HomeScriptedSource { ticket in
      let q = ticket.binding.query
      let prefix: String
      switch q.timeline {
      case .home: prefix = q.sort == "latest" ? "following" : "foryou"
      case .list: prefix = "list-\(q.owner ?? "x")"
      default: prefix = "other"
      }
      let (entries, delta) = makePostEntries(query: q, prefix: prefix, count: 35)
      return makeHomeDelivery(ticket: ticket, entries: entries, delta: delta)
    }
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let preferences = try await makePreferences(owner: owner)
    let pinList = PinnedTimelineItem(id: "pin-list-1", title: "My List", route: .list("list-1"))
    let navigation = SceneNavigation()
    navigation.bind(owner)
    navigation.syncPinned([pinList.id])

    let state = HomeHarnessState(account: owner)
    state.pinned = [pinList]
    // Cap retained segments to 2 so visiting For You -> Following -> Pinned List evicts For You.
    state.retentionLimit = 2

    let host = UIHostingController(
      rootView: HomeShellHarnessView(
        state: state, reader: reader, preferences: preferences, navigation: navigation,
        seen: seenStore, feedback: nil))
    let (window, previous) = try makeWindow(rootViewController: host)
    defer { tearDown(window, restoring: previous) }

    let forYouQuery = try #require(preferences.homeQuery(for: owner, sort: .ranked))

    // Wait for For You to load and scroll to mid-feed (row 10 + 24 pt).
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard let cv = self.findActiveTimelineCollectionView(in: host.view) else { return false }
      return cv.numberOfItems(inSection: 0) == 35 && cv.visibleCells.count > 0
    }
    weak var weakForYouCV: UICollectionView?
    weak var evictedController: TimelineCollectionViewController?
    let savedForYouNormalized: CGFloat
    let savedForYouAnchor: TimelineVisualAnchor
    do {
      let forYouCV = try #require(findActiveTimelineCollectionView(in: host.view))
      let forYouController = try #require(findController(for: forYouCV))
      weakForYouCV = forYouCV
      evictedController = forYouController
      let row10Frame = try #require(
        forYouCV.layoutAttributesForItem(at: IndexPath(item: 10, section: 0))?.frame)
      let targetOffsetY = row10Frame.minY + 24 - forYouCV.adjustedContentInset.top
      forYouCV.setContentOffset(CGPoint(x: 0, y: targetOffsetY), animated: false)
      forYouController.scrollViewDidScroll(forYouCV)
      forYouController.scrollViewDidEndDragging(forYouCV, willDecelerate: false)
      try await nextNativeFrame()
      savedForYouNormalized = forYouCV.contentOffset.y + forYouCV.adjustedContentInset.top
      savedForYouAnchor = try #require(forYouController.captureCurrentVisualAnchor())
    }
    let forYouFetchesBefore = await source.fetchCount(for: forYouQuery)
    await seenStore.reset()

    // Switch A -> B (Following): For You stays retained (detached), issues 0 refreshes and 0 exposures.
    preferences.set(.homeSort, value: HomeTimelineSort.latest.rawValue, owner: owner)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard let cv = self.findActiveTimelineCollectionView(in: host.view) else { return false }
      return cv !== weakForYouCV && cv.numberOfItems(inSection: 0) == 35
    }
    for _ in 0..<5 { try await nextNativeFrame() }
    #expect(await source.fetchCount(for: forYouQuery) == forYouFetchesBefore)
    #expect(await seenStore.count(for: forYouQuery) == 0)

    // Switch B -> A (still retained): zero-drift instant return, still 0 extra refreshes!
    preferences.set(.homeSort, value: HomeTimelineSort.ranked.rawValue, owner: owner)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return self.findActiveTimelineCollectionView(in: host.view) === weakForYouCV
    }
    do {
      let backCV = try #require(weakForYouCV)
      let immediatelyBack = backCV.contentOffset.y + backCV.adjustedContentInset.top
      #expect(abs(immediatelyBack - savedForYouNormalized) <= 1.0)
      try await nextNativeFrame()
      let settledBack = backCV.contentOffset.y + backCV.adjustedContentInset.top
      #expect(abs(settledBack - savedForYouNormalized) <= 1.0)
    }
    #expect(await source.fetchCount(for: forYouQuery) == forYouFetchesBefore)

    // Now switch A -> B -> C (Pinned List) with retentionLimit = 2 so A (For You) is EVICTED.
    preferences.set(.homeSort, value: HomeTimelineSort.latest.rawValue, owner: owner)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard let cv = self.findActiveTimelineCollectionView(in: host.view) else { return false }
      return cv !== weakForYouCV
    }
    navigation.showPinned(pinList.id)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard let cv = self.findActiveTimelineCollectionView(in: host.view),
        let controller = self.findController(for: cv)
      else { return false }
      return controller.currentInput?.query.timeline == .list
        && cv.numberOfItems(inSection: 0) == 35
    }
    try await waitForNativeFrame { evictedController == nil }
    #expect(evictedController == nil)

    // Return to evicted segment A (For You): recreated controller must land directly on saved anchor!
    navigation.showPinned(nil)
    preferences.set(.homeSort, value: HomeTimelineSort.ranked.rawValue, owner: owner)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard let cv = self.findActiveTimelineCollectionView(in: host.view),
        let controller = self.findController(for: cv)
      else { return false }
      return controller.currentInput?.query == forYouQuery && cv.numberOfItems(inSection: 0) == 35
        && cv.visibleCells.count > 0
    }
    let recreatedCV = try #require(findActiveTimelineCollectionView(in: host.view))
    let recreatedController = try #require(findController(for: recreatedCV))
    let restoredAnchor = try #require(recreatedController.captureCurrentVisualAnchor())
    #expect(restoredAnchor.itemID == savedForYouAnchor.itemID)
    #expect(abs(restoredAnchor.intraRowOffset - savedForYouAnchor.intraRowOffset) <= 2.0)
  }

  // MARK: - 3. Home reselection: all three modes, one-shot consumption, clear new posts without seen

  @Test(.timeLimit(.minutes(1)))
  func homeReselectionHonorsAllThreeModesClearsNewPostsAndRestoresSavedAnchorOnce() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let seenStore = HomeCountingSeenStore()
    let source = HomeScriptedSource { ticket in
      let (entries, delta) = makePostEntries(
        query: ticket.binding.query, prefix: "resel", count: 35)
      return makeHomeDelivery(ticket: ticket, entries: entries, delta: delta)
    }
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let preferences = try await makePreferences(owner: owner)
    let navigation = SceneNavigation()
    navigation.bind(owner)
    let state = HomeHarnessState(account: owner)
    state.reduceMotion = true  // deterministic synchronous top moves

    let host = UIHostingController(
      rootView: HomeShellHarnessView(
        state: state, reader: reader, preferences: preferences, navigation: navigation,
        seen: seenStore, feedback: nil))
    let (window, previous) = try makeWindow(rootViewController: host)
    defer { tearDown(window, restoring: previous) }

    let forYouQuery = try #require(preferences.homeQuery(for: owner, sort: .ranked))

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard let cv = self.findActiveTimelineCollectionView(in: host.view) else { return false }
      return cv.numberOfItems(inSection: 0) == 35 && cv.visibleCells.count > 0
    }
    let cv = try #require(findActiveTimelineCollectionView(in: host.view))
    let controller = try #require(findController(for: cv))

    func scrollToMidFeed() throws -> TimelineVisualAnchor {
      let frame = try #require(
        cv.layoutAttributesForItem(at: IndexPath(item: 10, section: 0))?.frame)
      cv.setContentOffset(
        CGPoint(x: 0, y: frame.minY + 18 - cv.adjustedContentInset.top), animated: false)
      controller.scrollViewDidScroll(cv)
      controller.scrollViewDidEndDragging(cv, willDecelerate: false)
      return try #require(controller.captureCurrentVisualAnchor())
    }

    func waitReselectionStage(
      _ label: String, _ condition: @escaping @MainActor () -> Bool
    ) async throws {
      do {
        try await waitForNativeFrame(condition)
      } catch {
        Issue.record(
          "Reselection timeout at \(label): atTop=\(controller.isAtTopForReselection) animating=\(controller.isAnimatingProgrammaticScroll) normOffset=\(cv.contentOffset.y + cv.adjustedContentInset.top) topInset=\(cv.adjustedContentInset.top) mode=\(preferences.homeReselection.rawValue)"
        )
        throw error
      }
    }

    // Mode 1: topThenRefresh -> first tap scrolls to top without refresh; second tap at top refreshes.
    preferences.set(.homeReselection, value: HomeReselection.topThenRefresh.rawValue)
    try await waitReselectionStage("mode1 pref") { preferences.homeReselection == .topThenRefresh }
    _ = try scrollToMidFeed()
    try await nextNativeFrame()
    let fetchesBeforeMode1 = await source.fetchCount(for: forYouQuery)
    navigation.reselect(.home)
    try await waitReselectionStage("mode1 tap1 top") {
      host.view.layoutIfNeeded()
      return controller.isAtTopForReselection && !controller.isAnimatingProgrammaticScroll
    }
    #expect(await source.fetchCount(for: forYouQuery) == fetchesBeforeMode1)

    navigation.reselect(.home)
    for _ in 0..<30 {
      if await source.fetchCount(for: forYouQuery) >= fetchesBeforeMode1 + 1 { break }
      try await nextNativeFrame()
    }
    let fetchesAfterSecondTap = await source.fetchCount(for: forYouQuery)
    #expect(fetchesAfterSecondTap >= fetchesBeforeMode1 + 1)

    // Mode 2: topAndRefresh -> mid-feed tap scrolls to top AND refreshes immediately.
    preferences.set(.homeReselection, value: HomeReselection.topAndRefresh.rawValue)
    try await waitReselectionStage("mode2 pref") { preferences.homeReselection == .topAndRefresh }
    _ = try scrollToMidFeed()
    try await nextNativeFrame()
    let fetchesBeforeMode2 = await source.fetchCount(for: forYouQuery)
    let revisionBeforeMode2 = controller.currentInput?.pageState?.revision ?? 0
    navigation.reselect(.home)
    try await waitReselectionStage("mode2 tap1 top") {
      host.view.layoutIfNeeded()
      return controller.isAtTopForReselection && !controller.isAnimatingProgrammaticScroll
    }
    func isRefreshSettled() -> Bool {
      guard (controller.currentInput?.pageState?.revision ?? 0) > revisionBeforeMode2 else {
        return false
      }
      if case .loading = controller.currentInput?.pageState?.loads[.refresh] { return false }
      return true
    }
    // Wait until the refresh has both fetched and settled in the page model.
    for _ in 0..<30 {
      if await source.fetchCount(for: forYouQuery) >= fetchesBeforeMode2 + 1, isRefreshSettled() {
        break
      }
      try await nextNativeFrame()
    }
    #expect(await source.fetchCount(for: forYouQuery) >= fetchesBeforeMode2 + 1)
    try await waitReselectionStage("mode2 refresh settled") { isRefreshSettled() }

    // Mode 3: topThenReturn -> mid-feed tap saves anchor and jumps to top; next tap restores exact
    // saved anchor; subsequent SwiftUI updates do NOT replay the scroll request.
    preferences.set(.homeReselection, value: HomeReselection.topThenReturn.rawValue)
    try await waitReselectionStage("mode3 pref") { preferences.homeReselection == .topThenReturn }
    try await nextNativeFrame()
    let savedMidAnchor = try scrollToMidFeed()
    try await nextNativeFrame()
    #expect(!controller.isAtTopForReselection)

    navigation.reselect(.home)
    try await waitReselectionStage("mode3 tap1 top") {
      host.view.layoutIfNeeded()
      return controller.isAtTopForReselection && !controller.isAnimatingProgrammaticScroll
    }

    navigation.reselect(.home)
    try await waitReselectionStage("mode3 tap2 return") {
      host.view.layoutIfNeeded()
      return !controller.isAtTopForReselection && !controller.isAnimatingProgrammaticScroll
    }
    let restoredAnchor = try #require(controller.captureCurrentVisualAnchor())
    #expect(restoredAnchor.itemID == savedMidAnchor.itemID)
    #expect(abs(restoredAnchor.intraRowOffset - savedMidAnchor.intraRowOffset) <= 2.0)

    // Verify one-shot request consumption: manually scrolling elsewhere + triggering a SwiftUI update
    // does NOT pull the user back to `savedMidAnchor`.
    cv.setContentOffset(CGPoint(x: 0, y: -cv.adjustedContentInset.top + 80), animated: false)
    controller.scrollViewDidScroll(cv)
    state.dynamicType = .medium
    try await nextNativeFrame()
    host.view.layoutIfNeeded()
    let afterUnrelatedUpdate = cv.contentOffset.y + cv.adjustedContentInset.top
    #expect(abs(afterUnrelatedUpdate - 80) <= 5.0)
  }

  // MARK: - 4. Cold start from cache lands on anchor first frame; refresh adds new posts with 0 drift

  @Test(.timeLimit(.minutes(1)))
  func coldStartCachedHomeLandsOnAnchorFirstFrameAndPrependedRefreshKeepsRowStationary()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let preferences = try await makePreferences(owner: owner)
    let query = try #require(preferences.homeQuery(for: owner, sort: .ranked))
    let (initialEntries, initialDelta) = makePostEntries(
      query: query, prefix: "cold", count: 35, baseSort: 1000)

    // Pre-populate disk cache with stale snapshot & saved anchor at entry 12 offset 28.
    let savedAnchor = ViewportAnchor(entryID: "cold-entry-12", offset: 28)
    do {
      let seedCache = try TimelineFileCache(root: root)
      let seedSource = HomeScriptedSource { ticket in
        makeHomeDelivery(ticket: ticket, entries: initialEntries, delta: initialDelta)
      }
      let seedReader = TimelineReader(
        store: TimelineStore(), cache: seedCache, source: seedSource)
      let seedBinding = try await seedReader.open(slotID: UUID(), query: query, account: owner)
      _ = try await seedReader.loadWithCacheResult(.refresh, binding: seedBinding)
      try await seedReader.viewport(savedAnchor, binding: seedBinding, observation: 1)
      try await seedReader.saveViewport(binding: seedBinding)
      await seedReader.close(seedBinding)
      await seedCache.close()
    }
    let cache = try TimelineFileCache(root: root)

    // Controlled refresh source that waits until we release 3 newly prepended posts.
    actor GatedRefreshSource: TimelineDataSource {
      private var continuation: CheckedContinuation<Void, Never>?
      private var released = false
      let newEntries: [TimelineEntry]
      let newDelta: EntityDelta
      init(entries: [TimelineEntry], delta: EntityDelta) {
        self.newEntries = entries
        self.newDelta = delta
      }
      func release() {
        released = true
        continuation?.resume()
        continuation = nil
      }
      func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
        if !released {
          await withCheckedContinuation { continuation = $0 }
        }
        return makeHomeDelivery(
          ticket: ticket, entries: newEntries, delta: newDelta, clear: false)
      }
      func validate(_ lease: RequestLease) {}
      func release(_ lease: RequestLease) {}
    }

    let (prependedEntries, prependedDelta) = makePostEntries(
      query: query, prefix: "fresh", count: 3, baseSort: 2000)
    let source = GatedRefreshSource(entries: prependedEntries, delta: prependedDelta)
    let reader = TimelineReader(store: TimelineStore(), cache: cache, source: source)
    let navigation = SceneNavigation()
    navigation.bind(owner)
    let state = HomeHarnessState(account: owner)
    state.reduceMotion = true

    let host = UIHostingController(
      rootView: HomeShellHarnessView(
        state: state, reader: reader, preferences: preferences, navigation: navigation,
        seen: nil, feedback: nil))
    let (window, previous) = try makeWindow(rootViewController: host)
    defer { tearDown(window, restoring: previous) }

    // Wait for cached rows to render; check first displayed frame is ALREADY on cold-entry-12!
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard let cv = self.findActiveTimelineCollectionView(in: host.view) else { return false }
      return cv.numberOfItems(inSection: 0) == 35 && cv.visibleCells.count > 0
    }
    let cv = try #require(findActiveTimelineCollectionView(in: host.view))
    let controller = try #require(findController(for: cv))
    let coldAnchor = try #require(controller.captureCurrentVisualAnchor())
    #expect(
      coldAnchor.itemID == .row(.entry(EntryIdentity(query: query, entryID: "cold-entry-12"))))
    #expect(abs(coldAnchor.intraRowOffset - 28) <= 2.0)

    let beforeCell = try #require(cv.cellForItem(at: IndexPath(item: 12, section: 0)))
    let beforeWindowMinY = beforeCell.convert(beforeCell.bounds, to: window).minY

    // Trigger and release 3 prepended posts from refresh: anchor row must not drift and new-post
    // notice must appear.
    controller.currentInput?.model.load(.refresh)
    await source.release()
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return cv.numberOfItems(inSection: 0) == 38
        && controller.currentInput?.model.hasNewPosts == true
    }
    let afterCell = try #require(cv.cellForItem(at: IndexPath(item: 15, section: 0)))
    let afterWindowMinY = afterCell.convert(afterCell.bounds, to: window).minY
    #expect(abs(afterWindowMinY - beforeWindowMinY) <= 1.0)
    #expect(controller.currentInput?.model.newPostCount == 3)

    // Consuming new posts jumps to top and clears the notice.
    let model = try #require(controller.currentInput?.model)
    #expect(model.consumeNewPosts(renderingID: model.renderingID))
    controller.performScrollToTop(animated: false)
    try await nextNativeFrame()
    #expect(controller.isAtTopForReselection)
    #expect(!model.hasNewPosts)
  }

  // MARK: - 5. Near-bottom long post expansion keeps top anchor stationary

  @Test(.timeLimit(.minutes(1)))
  func homeNearBottomLongPostExpansionKeepsTopVisibleRowStationary() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let source = HomeScriptedSource { ticket in
      let (entries, delta) = makePostEntries(
        query: ticket.binding.query, prefix: "longhome", count: 20, longIndex: 4)
      return makeHomeDelivery(ticket: ticket, entries: entries, delta: delta)
    }
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let preferences = try await makePreferences(owner: owner)
    let navigation = SceneNavigation()
    navigation.bind(owner)
    let state = HomeHarnessState(account: owner)

    let host = UIHostingController(
      rootView: HomeShellHarnessView(
        state: state, reader: reader, preferences: preferences, navigation: navigation,
        seen: nil, feedback: nil))
    let (window, previous) = try makeWindow(rootViewController: host)
    defer { tearDown(window, restoring: previous) }

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard let cv = self.findActiveTimelineCollectionView(in: host.view) else { return false }
      return cv.numberOfItems(inSection: 0) == 20 && cv.visibleCells.count > 0
    }
    let cv = try #require(findActiveTimelineCollectionView(in: host.view))
    let controller = try #require(findController(for: cv))

    // Scroll mid-feed so long post 4 sits in the lower half of the visible viewport with a
    // non-zero top offset.
    cv.setContentOffset(
      CGPoint(x: 0, y: -cv.adjustedContentInset.top + 120), animated: false)
    controller.scrollViewDidScroll(cv)
    do {
      try await waitForNativeFrame {
        host.view.layoutIfNeeded()
        return self.findControl(in: host.view, id: "post-expand") != nil
      }
    } catch {
      Issue.record(
        "post-expand never appeared: collapse=\(preferences.collapseLongPosts) limit=\(preferences.postLineLimit) offset=\(cv.contentOffset.y + cv.adjustedContentInset.top) visible=\(cv.indexPathsForVisibleItems.map(\.item))"
      )
      throw error
    }

    let beforeOffset = cv.contentOffset.y + cv.adjustedContentInset.top
    let beforeAnchor = try #require(controller.captureCurrentVisualAnchor())
    let expand = try #require(findControl(in: host.view, id: "post-expand"))
    let beforeTitle = expand.currentTitle ?? "nil"
    let beforeCellFrame = cv.cellForItem(at: IndexPath(item: 4, section: 0))?.frame ?? .zero
    let beforeExpandMinY = expand.convert(expand.bounds, to: cv).minY
    expand.sendActions(for: .touchUpInside)

    let showLess = String(localized: "Show less")
    do {
      try await waitForNativeFrame {
        host.view.layoutIfNeeded()
        guard let button = self.findControl(in: host.view, id: "post-expand") else {
          return false
        }
        return button.currentTitle == showLess
          && button.convert(button.bounds, to: cv).minY > beforeExpandMinY + 40
      }
    } catch {
      let button = findControl(in: host.view, id: "post-expand")
      let afterCellFrame = cv.cellForItem(at: IndexPath(item: 4, section: 0))?.frame ?? .zero
      let layoutFrame =
        cv.layoutAttributesForItem(at: IndexPath(item: 4, section: 0))?.frame ?? .zero
      Issue.record(
        "post-expand diag: beforeTitle=\(beforeTitle) afterTitle=\(button?.currentTitle ?? "nil") showLess=\(showLess) beforeMinY=\(beforeExpandMinY) afterMinY=\(button?.convert(button?.bounds ?? .zero, to: cv).minY ?? -1) beforeCell=\(beforeCellFrame) afterCell=\(afterCellFrame) layout4=\(layoutFrame) offset=\(cv.contentOffset.y + cv.adjustedContentInset.top) bounds=\(cv.bounds)"
      )
      throw error
    }
    let afterOffset = cv.contentOffset.y + cv.adjustedContentInset.top
    let afterAnchor = try #require(controller.captureCurrentVisualAnchor())
    #expect(abs(afterOffset - beforeOffset) <= 1.0)
    #expect(afterAnchor.itemID == beforeAnchor.itemID)
  }

  // MARK: - 6. Reading chrome hiding gives strip bar backdrop covering status bar without jitter

  @Test(.timeLimit(.minutes(1)))
  func homeReadingChromeHideGivesStripBackdropCoveringStatusBarAndRestoresCleanly() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let source = HomeScriptedSource { ticket in
      let (entries, delta) = makePostEntries(
        query: ticket.binding.query, prefix: "chrome", count: 40)
      return makeHomeDelivery(ticket: ticket, entries: entries, delta: delta)
    }
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let preferences = try await makePreferences(owner: owner)
    preferences.set(.homeChrome, value: HomeChrome.titleAndTabs.rawValue)
    let navigation = SceneNavigation()
    navigation.bind(owner)
    let state = HomeHarnessState(account: owner)

    let host = UIHostingController(
      rootView: HomeShellHarnessView(
        state: state, reader: reader, preferences: preferences, navigation: navigation,
        seen: nil, feedback: nil))
    let (window, previous) = try makeWindow(rootViewController: host)
    defer { tearDown(window, restoring: previous) }

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard let cv = self.findActiveTimelineCollectionView(in: host.view) else { return false }
      return cv.numberOfItems(inSection: 0) == 40 && cv.visibleCells.count > 0
    }
    let cv = try #require(findActiveTimelineCollectionView(in: host.view))
    let controller = try #require(findController(for: cv))
    let edgeBefore = try #require(findEdgeInteraction(in: host.view))
    let stripMinYBefore = edgeBefore.view.convert(edgeBefore.view.bounds, to: window).minY
    let topInsetBefore = cv.adjustedContentInset.top

    // Scroll down past the chrome-hide threshold.
    scrollThroughReadingChrome(cv: cv, controller: controller, deltaY: 220)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard state.chrome.hides(owner: self.owner, tab: .home, depth: 0, tabs: true) else {
        return false
      }
      let nextMinY = edgeBefore.view.convert(edgeBefore.view.bounds, to: window).minY
      let nextMaxY = edgeBefore.view.convert(edgeBefore.view.bounds, to: window).maxY
      return nextMinY < stripMinYBefore - 15 && abs(cv.adjustedContentInset.top - nextMaxY) <= 2.0
    }

    let stripMinYHidden = edgeBefore.view.convert(edgeBefore.view.bounds, to: window).minY
    let stripMaxYHidden = edgeBefore.view.convert(edgeBefore.view.bounds, to: window).maxY
    let topInsetHidden = cv.adjustedContentInset.top
    // Navigation bar hid so strip moved up under the status bar and top inset decreased accordingly.
    #expect(stripMinYHidden < stripMinYBefore - 15)
    #expect(topInsetHidden < topInsetBefore - 15)
    #expect(
      abs(topInsetHidden - stripMaxYHidden) <= 2.0,
      "topInsetHidden=\(topInsetHidden) strip=[\(stripMinYHidden)..\(stripMaxYHidden)] addTop=\(controller.additionalSafeAreaInsets.top)"
    )

    // Scroll upward to restore chrome.
    scrollThroughReadingChrome(cv: cv, controller: controller, deltaY: -120)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return !state.chrome.hides(owner: self.owner, tab: .home, depth: 0)
        && abs(cv.adjustedContentInset.top - topInsetBefore) <= 2.0
    }
    #expect(abs(cv.adjustedContentInset.top - topInsetBefore) <= 2.0)
  }

  // MARK: - 7. Bottom topic-fallback notice & Top hidden-post-types banner do not occlude rows

  @Test(.timeLimit(.minutes(1)))
  func topicFallbackBottomNoticeAndHiddenPostTypesTopBannerInsetCollectionView() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let source = HomeScriptedSource { ticket in
      let (entries, delta) = makePostEntries(
        query: ticket.binding.query, prefix: "insets", count: 25, repostIndices: [0, 2])
      return makeHomeDelivery(ticket: ticket, entries: entries, delta: delta)
    }
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)

    // Part A: Account preference read failure shows bottom topic notice; last row must not be covered.
    do {
      let failingPrefs = try await makePreferences(owner: owner, failingAccountRead: true)
      let navigation = SceneNavigation()
      navigation.bind(owner)
      let state = HomeHarnessState(account: owner)
      let host = UIHostingController(
        rootView: HomeShellHarnessView(
          state: state, reader: reader, preferences: failingPrefs, navigation: navigation,
          seen: nil, feedback: nil))
      let (window, previous) = try makeWindow(rootViewController: host)
      defer { tearDown(window, restoring: previous) }

      try await waitForNativeFrame {
        host.view.layoutIfNeeded()
        guard let cv = self.findActiveTimelineCollectionView(in: host.view),
          let controller = self.findController(for: cv)
        else { return false }
        return cv.numberOfItems(inSection: 0) == 25 && controller.bottomStatusInsetHeight > 20
      }
      try await nextNativeFrame()
      let cv = try #require(findActiveTimelineCollectionView(in: host.view))
      let controller = try #require(findController(for: cv))
      let tabBar = try #require(findTabBar(in: host.view))
      let tabMinY = tabBar.convert(tabBar.bounds, to: window).minY
      let noticeMinY =
        findAccessibilityFrame(withID: "home-topic-choices-unavailable", in: host.view)?.minY
        ?? (tabMinY - controller.bottomStatusInsetHeight)
      #expect(controller.bottomStatusInsetHeight > 20)
      #expect(
        controller.additionalSafeAreaInsets.bottom >= controller.bottomStatusInsetHeight - 0.5)

      // Scroll to very bottom (first materialize tail cells so self-sizing settles contentSize).
      let lastIP = IndexPath(item: 24, section: 0)
      cv.scrollToItem(at: lastIP, at: .bottom, animated: false)
      cv.layoutIfNeeded()
      try await nextNativeFrame()
      for _ in 0..<3 {
        let maxOffsetY = max(
          -cv.adjustedContentInset.top,
          cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
        cv.setContentOffset(CGPoint(x: 0, y: maxOffsetY), animated: false)
        cv.layoutIfNeeded()
      }
      try await nextNativeFrame()
      let lastCell = try #require(cv.cellForItem(at: lastIP))
      let lastMaxY = lastCell.convert(lastCell.bounds, to: window).maxY
      #expect(lastMaxY <= noticeMinY + 2.0, "lastMaxY=\(lastMaxY) noticeMinY=\(noticeMinY)")
    }

    // Part B: Hidden post types banner appears below strip; first row must sit below banner.
    do {
      let rootB = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: rootB) }
      let readerB = TimelineReader(
        store: TimelineStore(), cache: try TimelineFileCache(root: rootB), source: source)
      let prefs = try await makePreferences(owner: owner)
      let query = try #require(prefs.homeQuery(for: owner, sort: .ranked))
      prefs.setHiddenPostTypes([.reposts], for: query, owner: owner)
      try await waitForNativeFrame {
        prefs.hiddenPostTypes(for: query, owner: self.owner) == [.reposts]
      }
      let navigation = SceneNavigation()
      navigation.bind(owner)
      let state = HomeHarnessState(account: owner)
      let host = UIHostingController(
        rootView: HomeShellHarnessView(
          state: state, reader: readerB, preferences: prefs, navigation: navigation,
          seen: nil, feedback: nil))
      let (window, previous) = try makeWindow(rootViewController: host)
      defer { tearDown(window, restoring: previous) }

      do {
        try await waitForNativeFrame {
          host.view.layoutIfNeeded()
          guard let cv = self.findActiveTimelineCollectionView(in: host.view),
            let controller = self.findController(for: cv)
          else { return false }
          return cv.numberOfItems(inSection: 0) == 23 && controller.topStatusInsetHeight > 20
        }
      } catch {
        let cv = findActiveTimelineCollectionView(in: host.view)
        let controller = cv.flatMap { findController(for: $0) }
        Issue.record(
          "Part B timeout: items=\(cv?.numberOfItems(inSection: 0) ?? -1) topStatus=\(controller?.topStatusInsetHeight ?? -1) extraTop=\(controller?.extraTopInsetHeight ?? -1) hidden=\(prefs.hiddenPostTypes(for: query, owner: owner))"
        )
        throw error
      }
      try await nextNativeFrame()
      let cv = try #require(findActiveTimelineCollectionView(in: host.view))
      let controller = try #require(findController(for: cv))
      let edge = try #require(findEdgeInteraction(in: host.view))
      let stripMaxY = edge.view.convert(edge.view.bounds, to: window).maxY
      let bannerMaxY =
        findAccessibilityFrame(withID: "timeline-clear-type-filters", in: host.view)?.maxY
        ?? (stripMaxY + controller.topStatusInsetHeight)
      #expect(controller.topStatusInsetHeight > 20)
      let firstCell = try #require(cv.cellForItem(at: IndexPath(item: 0, section: 0)))
      let firstMinY = firstCell.convert(firstCell.bounds, to: window).minY
      #expect(firstMinY >= bannerMaxY - 2.0, "firstMinY=\(firstMinY) bannerMaxY=\(bannerMaxY)")
    }
  }

  // MARK: - 8. Account switching leaves zero instances, positions, or content from old account

  @Test(.timeLimit(.minutes(1)))
  func switchingAccountClearsOldHomeInstancesPositionsAndContent() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let accountA = AccountRef(id: AccountID(userID: "acct-alpha"), sessionGeneration: 1)
    let accountB = AccountRef(id: AccountID(userID: "acct-beta"), sessionGeneration: 1)

    let source = HomeScriptedSource { ticket in
      let prefix = ticket.binding.account.id == accountA.id ? "alpha" : "beta"
      let (entries, delta) = makePostEntries(query: ticket.binding.query, prefix: prefix, count: 28)
      return makeHomeDelivery(ticket: ticket, entries: entries, delta: delta)
    }
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let preferences = try await makePreferences(owner: accountA)
    let navigation = SceneNavigation()
    navigation.bind(accountA)
    let state = HomeHarnessState(account: accountA)

    let host = UIHostingController(
      rootView: HomeShellHarnessView(
        state: state, reader: reader, preferences: preferences, navigation: navigation,
        seen: nil, feedback: nil))
    let (window, previous) = try makeWindow(rootViewController: host)
    defer { tearDown(window, restoring: previous) }

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard let cv = self.findActiveTimelineCollectionView(in: host.view) else { return false }
      return cv.numberOfItems(inSection: 0) == 28 && cv.visibleCells.count > 0
    }
    weak var weakCVA: UICollectionView?
    weak var weakControllerA: TimelineCollectionViewController?
    weak var weakModelA: TimelinePageModel?
    do {
      let cvA = try #require(findActiveTimelineCollectionView(in: host.view))
      let controllerA = try #require(findController(for: cvA))
      weakCVA = cvA
      weakControllerA = controllerA
      weakModelA = controllerA.currentInput?.model

      // Scroll account A mid-feed so we can verify account B does not inherit A's offset.
      cvA.setContentOffset(CGPoint(x: 0, y: -cvA.adjustedContentInset.top + 420), animated: false)
      controllerA.scrollViewDidScroll(cvA)
      try await nextNativeFrame()
    }

    // Switch to account B.
    preferences.select(accountB)
    try await waitForNativeFrame {
      preferences.account == accountB && preferences.accountState == .ready
    }
    navigation.bind(accountB)
    state.account = accountB
    state.chrome = ReadingChromeCoordinator(owner: accountB)

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard let cv = self.findActiveTimelineCollectionView(in: host.view),
        let controller = self.findController(for: cv)
      else { return false }
      return controller.currentInput?.account == accountB
        && cv.numberOfItems(inSection: 0) == 28
        && controller.currentInput?.rows.first?.id.entryID.hasPrefix("beta-") == true
    }

    let cvB = try #require(findActiveTimelineCollectionView(in: host.view))
    let controllerB = try #require(findController(for: cvB))
    #expect(cvB !== weakCVA)
    #expect(controllerB.isAtTopForReselection)
    #expect(controllerB.currentInput?.rows.allSatisfy { $0.id.entryID.hasPrefix("beta-") } == true)
    try await waitForNativeFrame { weakControllerA == nil && weakModelA == nil }
    #expect(weakControllerA == nil)
    #expect(weakModelA == nil)
  }

  // MARK: - 9. Deallocation after visiting multiple segments

  @Test(.timeLimit(.minutes(1)))
  func tearingDownHomeReleasesAllRetainedSegmentControllersAndModels() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let source = HomeScriptedSource { ticket in
      let (entries, delta) = makePostEntries(
        query: ticket.binding.query, prefix: "dealloc", count: 16)
      return makeHomeDelivery(ticket: ticket, entries: entries, delta: delta)
    }
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let preferences = try await makePreferences(owner: owner)
    let pin = PinnedTimelineItem(id: "pin-topic", title: "Topic", route: .topic("t-1"))
    let navigation = SceneNavigation()
    navigation.bind(owner)
    navigation.syncPinned([pin.id])

    weak var weakForYouVC: TimelineCollectionViewController?
    weak var weakForYouModel: TimelinePageModel?
    weak var weakFollowingVC: TimelineCollectionViewController?
    weak var weakFollowingModel: TimelinePageModel?
    weak var weakPinnedVC: TimelineCollectionViewController?
    weak var weakPinnedModel: TimelinePageModel?

    do {
      let state = HomeHarnessState(account: owner)
      state.pinned = [pin]
      let host = UIHostingController(
        rootView: HomeShellHarnessView(
          state: state, reader: reader, preferences: preferences, navigation: navigation,
          seen: nil, feedback: nil))
      let (window, previous) = try makeWindow(rootViewController: host)
      defer { tearDown(window, restoring: previous) }

      // Visit For You
      try await waitForNativeFrame {
        host.view.layoutIfNeeded()
        return self.findActiveTimelineCollectionView(in: host.view)?.numberOfItems(inSection: 0)
          == 16
      }
      if let cv = findActiveTimelineCollectionView(in: host.view),
        let vc = findController(for: cv)
      {
        weakForYouVC = vc
        weakForYouModel = vc.currentInput?.model
      }

      // Visit Following
      preferences.set(.homeSort, value: HomeTimelineSort.latest.rawValue, owner: owner)
      try await waitForNativeFrame {
        host.view.layoutIfNeeded()
        guard let cv = self.findActiveTimelineCollectionView(in: host.view),
          let vc = self.findController(for: cv)
        else { return false }
        return vc !== weakForYouVC && cv.numberOfItems(inSection: 0) == 16
      }
      if let cv = findActiveTimelineCollectionView(in: host.view),
        let vc = findController(for: cv)
      {
        weakFollowingVC = vc
        weakFollowingModel = vc.currentInput?.model
      }

      // Visit Pinned Topic
      navigation.showPinned(pin.id)
      try await waitForNativeFrame {
        host.view.layoutIfNeeded()
        guard let cv = self.findActiveTimelineCollectionView(in: host.view),
          let vc = self.findController(for: cv)
        else { return false }
        return vc.currentInput?.query.timeline == .topic && cv.numberOfItems(inSection: 0) == 16
      }
      if let cv = findActiveTimelineCollectionView(in: host.view),
        let vc = findController(for: cv)
      {
        weakPinnedVC = vc
        weakPinnedModel = vc.currentInput?.model
      }

      #expect(weakForYouVC != nil && weakFollowingVC != nil && weakPinnedVC != nil)
    }

    try await waitForNativeFrame {
      weakForYouVC == nil && weakForYouModel == nil && weakFollowingVC == nil
        && weakFollowingModel == nil && weakPinnedVC == nil && weakPinnedModel == nil
    }
    #expect(weakForYouVC == nil)
    #expect(weakForYouModel == nil)
    #expect(weakFollowingVC == nil)
    #expect(weakFollowingModel == nil)
    #expect(weakPinnedVC == nil)
    #expect(weakPinnedModel == nil)
  }

  // MARK: - 10. For You retained feedback undo bar renders as a collection item

  @Test(.timeLimit(.minutes(1)))
  func forYouRetainedFeedbackRendersAsCollectionItemAndClearsOnUndo() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    actor BindingRecorder {
      var binding: TimelineBinding?
      func record(_ value: TimelineBinding) { binding = value }
    }
    let recorder = BindingRecorder()
    let source = HomeScriptedSource { ticket in
      await recorder.record(ticket.binding)
      let (entries, delta) = makePostEntries(
        query: ticket.binding.query, prefix: "fbhome", count: 12)
      return makeHomeDelivery(ticket: ticket, entries: entries, delta: delta)
    }
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let preferences = try await makePreferences(owner: owner)
    let action = TimelineFeedback.Action(
      id: "less-often",
      type: "DontLike",
      prompt: "Not interested in this post",
      confirmation: "Thanks. We will show fewer posts like this.",
      childKeys: [],
      hasUndo: true,
      encodedFeedbackRequest: nil,
      percentEncodedQuery: "action=dontlike")
    let tree = TimelineFeedback(roots: ["less-often"], actions: ["less-often": action])
    let feedbackService = HomeStubFeedbackService(tree: tree)
    let feedbackModel = TimelineFeedbackModel(source: feedbackService, owner: owner)
    let navigation = SceneNavigation()
    navigation.bind(owner)
    let state = HomeHarnessState(account: owner)

    let host = UIHostingController(
      rootView: HomeShellHarnessView(
        state: state, reader: reader, preferences: preferences, navigation: navigation,
        seen: nil, feedback: feedbackModel))
    let (window, previous) = try makeWindow(rootViewController: host)
    defer { tearDown(window, restoring: previous) }

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return self.findActiveTimelineCollectionView(in: host.view)?.numberOfItems(inSection: 0) == 12
    }

    // Record feedback for an entry that has already left the For You page.
    let binding = try #require(await recorder.binding)
    let orphanPosition = FeedbackPosition(
      binding: binding,
      generation: 99,
      entryID: "departed-entry")
    await feedbackModel.perform(orphanPosition, key: "less-often")
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard let cv = self.findActiveTimelineCollectionView(in: host.view) else { return false }
      return cv.numberOfItems(inSection: 0) == 13
    }
    let cv = try #require(findActiveTimelineCollectionView(in: host.view))
    let controller = try #require(findController(for: cv))
    #expect(controller.currentInput?.items.first == .retainedFeedback(orphanPosition))

    // Undo clears the retained feedback item from the collection view.
    await feedbackModel.perform(orphanPosition, undo: true)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return cv.numberOfItems(inSection: 0) == 12
    }
    #expect(controller.currentInput?.items.first != .retainedFeedback(orphanPosition))
  }
}

private actor HomeStubFeedbackService: TimelineFeedbackServing {
  let tree: TimelineFeedback
  private var saved: [FeedbackPosition: FeedbackState] = [:]

  init(tree: TimelineFeedback) {
    self.tree = tree
  }

  func state(_ position: FeedbackPosition) async -> FeedbackState? {
    saved[position]
  }

  func perform(
    _ position: FeedbackPosition, key: String?, undo: Bool, retryUnknown: Bool
  ) async -> FeedbackState? {
    if undo {
      let cleared = FeedbackState(position: position, tree: tree, stack: [])
      saved[position] = cleared
      return cleared
    }
    var next = FeedbackState(
      position: position, tree: tree, stack: key.map { [$0] } ?? [])
    next.lastConfirmation = key.flatMap { tree.actions[$0]?.confirmation }
    saved[position] = next
    return next
  }
}
