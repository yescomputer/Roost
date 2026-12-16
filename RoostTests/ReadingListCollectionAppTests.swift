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

private actor ReadingListTestImages: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) throws -> LoadedImage { throw ImageLoadError.unavailable }
}

private actor ScriptedReadingListSource: TimelineDataSource {
  enum Step: Sendable {
    case succeed(
      [TimelineEntry], EntityDelta, cursors: [CursorPosition: FieldInput<TimelineCursor>] = [:])
    case suspendAndSucceed([TimelineEntry], EntityDelta)
    case fail(any Error)
  }

  private var steps: [Step]
  private var continuation: CheckedContinuation<Void, Never>?
  private var released = false
  private(set) var tickets: [TimelineLoadTicket] = []

  init(_ steps: [Step]) { self.steps = steps }

  func release() {
    released = true
    continuation?.resume()
    continuation = nil
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    tickets.append(ticket)
    let step = steps.isEmpty ? .fail(URLError(.timedOut)) : steps.removeFirst()
    switch step {
    case .fail(let error):
      throw error
    case .suspendAndSucceed(let entries, let delta):
      if !released {
        await withCheckedContinuation { continuation = $0 }
      }
      released = false
      return makeDelivery(ticket: ticket, entries: entries, delta: delta, cursors: [:])
    case .succeed(let entries, let delta, let cursors):
      return makeDelivery(ticket: ticket, entries: entries, delta: delta, cursors: cursors)
    }
  }

  private func makeDelivery(
    ticket: TimelineLoadTicket,
    entries: [TimelineEntry],
    delta: EntityDelta,
    cursors: [CursorPosition: FieldInput<TimelineCursor>]
  ) -> TimelineReadDelivery {
    let instructions: [TimelineInstruction] =
      ticket.direction == .refresh ? [.clear, .add(entries)] : [.add(entries)]
    let batch = NormalizedBatch(
      entities: delta,
      patch: TimelinePatch(
        query: ticket.binding.query, direction: ticket.direction,
        instructions: instructions, cursors: cursors),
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

private actor WindowTrimmingSource: TimelineDataSource {
  private(set) var tickets: [TimelineLoadTicket] = []

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    tickets.append(ticket)
    let start = ticket.direction == .refresh ? 0 : Int(ticket.cursor?.token.dropFirst(5) ?? "") ?? 0
    let range = start..<(start + 30)
    let query = ticket.binding.query
    var delta = EntityDelta()
    delta.posts = range.map { idx in
      var patch = PostPatch(id: PostIdentity(postID: "win-post-\(idx)"))
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: "Window post \(idx) body for trimmed window navigation.",
            textRevision: "win-\(idx)", indexUnit: .utf16)))
      return patch
    }
    let entries = range.map { idx in
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "row-\(idx)"),
        sortIndex: String(100_000 - idx),
        content: .item(.post(.present(PostIdentity(postID: "win-post-\(idx)")), repost: nil)))
    }
    let batch = NormalizedBatch(
      entities: delta,
      patch: TimelinePatch(
        query: query, direction: ticket.direction, instructions: [.add(entries)],
        cursors: [
          .bottom: .value(
            TimelineCursor(token: "page-\(range.upperBound)", context: "win-context"))
        ]),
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

private actor SegmentedNotificationSource: TimelineDataSource {
  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    let query = ticket.binding.query
    let key = query.child ?? "all"
    var entries: [TimelineEntry] = []
    var posts: [PostPatch] = []
    for index in 0..<18 {
      let postID = PostIdentity(postID: "\(key)-post-\(index)")
      var post = PostPatch(id: postID)
      post.content = .value(
        .plain(
          TextDocument(
            rawText: "\(key.capitalized) notification target body \(index).",
            textRevision: "np-\(key)-\(index)", indexUnit: .utf16)))
      posts.append(post)
      let notifID = "notif-\(key)-\(index)"
      let notif = TimelineNotification(
        id: notifID,
        icon: key == "mentions" ? "mention_icon" : "heart_icon",
        message: TextDocument(
          rawText: "\(key.capitalized) notification \(index)",
          textRevision: "nm-\(key)-\(index)", indexUnit: .utf16),
        targets: [.present(postID)],
        actors: nil,
        createdAt: Date(timeIntervalSince1970: 1_760_000_000 - Double(index * 60)),
        url: nil)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: notifID),
          sortIndex: String(500 - index),
          content: .item(.notification(notif))))
    }
    var delta = EntityDelta()
    delta.posts = posts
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

@MainActor
private final class FrameAnchorSampler: NSObject {
  struct Sample: Sendable {
    let offsetY: CGFloat
    let topInset: CGFloat
    let rowMinY: CGFloat?
    let drift: CGFloat?
  }

  private var displayLink: CADisplayLink?
  private let expectedRelativeTopY: CGFloat
  private let measure: @MainActor () -> (offsetY: CGFloat, topInset: CGFloat, rowMinY: CGFloat?)
  private(set) var samples: [Sample] = []

  init(
    expectedRelativeTopY: CGFloat,
    measure: @escaping @MainActor () -> (offsetY: CGFloat, topInset: CGFloat, rowMinY: CGFloat?)
  ) {
    self.expectedRelativeTopY = expectedRelativeTopY
    self.measure = measure
    super.init()
  }

  func recordNow() {
    let m = measure()
    let rel = m.rowMinY.map { $0 - (m.offsetY + m.topInset) }
    let drift = rel.map { abs($0 - expectedRelativeTopY) }
    samples.append(
      Sample(offsetY: m.offsetY, topInset: m.topInset, rowMinY: m.rowMinY, drift: drift))
  }

  func start() {
    stop()
    let link = CADisplayLink(target: self, selector: #selector(onTick))
    displayLink = link
    link.add(to: .main, forMode: .common)
  }

  @objc private func onTick() { recordNow() }

  func stop() {
    displayLink?.invalidate()
    displayLink = nil
  }

  var maxDrift: CGFloat { samples.compactMap(\.drift).max() ?? .nan }
  var finalDrift: CGFloat { samples.last?.drift ?? .nan }
}

@MainActor @Observable private final class SegmentedNotifState {
  var selected: NotificationTab = .all
  var visited: Set<NotificationTab> = [.all]
}

@MainActor @Observable private final class OwnerHeaderHarnessState {
  var revision: UInt64 = 1
  var summaryLines = 2
}

@Suite(.serialized) @MainActor struct ReadingListCollectionAppTests {
  private let owner = AccountRef(id: AccountID(userID: "list-cv-reader"), sessionGeneration: 1)
  private let mediaEnv = MediaEnvironment(
    isExpensive: false, isConstrained: false, isLowPower: false)

  private func findCollectionView(in view: UIView, id: String? = nil) -> UICollectionView? {
    if let cv = view as? UICollectionView, id == nil || cv.accessibilityIdentifier == id {
      return cv
    }
    return view.subviews.lazy.compactMap { findCollectionView(in: $0, id: id) }.first
  }

  private func findAllCollectionViews(in view: UIView) -> [UICollectionView] {
    let own = (view as? UICollectionView).map { [$0] } ?? []
    return own + view.subviews.flatMap(findAllCollectionViews)
  }

  private func findAllScrollViews(in view: UIView) -> [UIScrollView] {
    let own = (view as? UIScrollView).map { [$0] } ?? []
    return own + view.subviews.flatMap(findAllScrollViews)
  }

  private func findController(for collectionView: UICollectionView)
    -> TimelineCollectionViewController?
  {
    var responder: UIResponder? = collectionView.next
    while let current = responder {
      if let controller = current as? TimelineCollectionViewController { return controller }
      responder = current.next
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

  private func findControls(in view: UIView, id: String) -> [BoundedPostControl] {
    var result: [BoundedPostControl] = []
    if let control = view as? BoundedPostControl, control.accessibilityIdentifier == id {
      result.append(control)
    }
    for sub in view.subviews {
      result.append(contentsOf: findControls(in: sub, id: id))
    }
    return result
  }

  private func findButtons(in view: UIView, id: String) -> [UIButton] {
    var result: [UIButton] = []
    if let button = view as? UIButton, button.accessibilityIdentifier == id {
      result.append(button)
    }
    for sub in view.subviews {
      result.append(contentsOf: findButtons(in: sub, id: id))
    }
    return result
  }

  private func findAccessibilityElement(withID id: String, in view: UIView) -> NSObject? {
    if view.accessibilityIdentifier == id {
      return view
    }
    if let elements = view.accessibilityElements {
      for element in elements {
        if let found = findAccessibilityElement(withID: id, inElement: element) { return found }
      }
    }
    let count = view.accessibilityElementCount()
    if count != NSNotFound, count > 0 {
      for index in 0..<count {
        if let child = view.accessibilityElement(at: index),
          let found = findAccessibilityElement(withID: id, inElement: child)
        {
          return found
        }
      }
    }
    for sub in view.subviews {
      if let found = findAccessibilityElement(withID: id, in: sub) { return found }
    }
    return nil
  }

  private func findAccessibilityElement(withID id: String, inElement element: Any) -> NSObject? {
    if let identifiable = element as? any UIAccessibilityIdentification,
      identifiable.accessibilityIdentifier == id,
      let object = element as? NSObject
    {
      return object
    }
    if let view = element as? UIView {
      return findAccessibilityElement(withID: id, in: view)
    }
    if let object = element as? NSObject {
      if let children = object.accessibilityElements {
        for child in children {
          if let found = findAccessibilityElement(withID: id, inElement: child) { return found }
        }
      }
      let count = object.accessibilityElementCount()
      if count != NSNotFound, count > 0 {
        for index in 0..<count {
          if let child = object.accessibilityElement(at: index),
            let found = findAccessibilityElement(withID: id, inElement: child)
          {
            return found
          }
        }
      }
    }
    return nil
  }

  private func findAccessibilityFrame(withID id: String, in view: UIView) -> CGRect? {
    guard let element = findAccessibilityElement(withID: id, in: view) else { return nil }
    if let foundView = element as? UIView {
      return foundView.convert(foundView.bounds, to: nil)
    }
    let frame = element.accessibilityFrame
    return (frame.width > 0 && frame.height > 0) ? frame : nil
  }

  private func makePostsBatch(
    query: QueryIdentity,
    range: Range<Int>,
    prefix: String = "entry",
    longBody: Bool = false,
    sortBase: Int = 50_000
  ) -> ([TimelineEntry], EntityDelta) {
    let authorID = UserIdentity(userID: "list-author")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Reading Author")
    author.username = .value("reading_author")
    var entries: [TimelineEntry] = []
    var posts: [PostPatch] = []
    for idx in range {
      let postID = PostIdentity(postID: "\(prefix)-post-\(idx)")
      var patch = PostPatch(id: postID)
      patch.author = .value(authorID)
      let body: String
      if longBody {
        body =
          "Post \(prefix)-\(idx) opening header.\n"
          + (1...14).map { "Collapsible line \($0) for item \(prefix)-\(idx) in reading list." }
          .joined(separator: "\n")
      } else {
        body =
          "Post \(prefix)-\(idx): "
          + String(repeating: "Readable sentence for timeline testing. ", count: 2 + (idx % 3))
      }
      patch.content = .value(
        .plain(TextDocument(rawText: body, textRevision: "rev-\(prefix)-\(idx)", indexUnit: .utf16))
      )
      posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "\(prefix)-\(idx)"),
          sortIndex: String(sortBase - idx),
          content: .item(.post(.present(postID), repost: nil))))
    }
    var delta = EntityDelta()
    delta.users = [author]
    delta.posts = posts
    return (entries, delta)
  }

  private func seedCache(
    root: URL,
    query: QueryIdentity,
    entries: [TimelineEntry],
    delta: EntityDelta,
    viewport: ViewportAnchor
  ) async throws {
    let cache = try TimelineFileCache(root: root)
    let source = ScriptedReadingListSource([.succeed(entries, delta)])
    let reader = TimelineReader(store: TimelineStore(), cache: cache, source: source)
    let binding = try await reader.open(slotID: UUID(), query: query, account: owner)
    _ = try await reader.loadWithCacheResult(.refresh, binding: binding)
    try await reader.viewport(viewport, binding: binding, observation: 1)
    try await reader.saveViewport(binding: binding)
    await reader.close(binding)
    await cache.close()
  }

  // MARK: - 1. Opening with Cached Content Restores Saved Anchor on First Frame (and Top Stays Top)

  @Test(.timeLimit(.minutes(1)))
  func openingCachedListLandsAtSavedAnchorOnFirstFrameWithoutIntermediateJump() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(account: owner.id, timeline: .topic, owner: "swift-topic")
    let (entries, delta) = makePostsBatch(query: query, range: 0..<30)
    let savedAnchor = ViewportAnchor(entryID: "entry-14", offset: 36)
    try await seedCache(
      root: root, query: query, entries: entries, delta: delta, viewport: savedAnchor)

    let coldReader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: ScriptedReadingListSource([]))
    let model = TimelinePageModel()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)

    var firstDisplayedTops: [CGFloat] = []
    let targetItemID = TimelineListItemID.row(
      .entry(EntryIdentity(query: query, entryID: "entry-14")))

    let host = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: query, account: owner, reader: coldReader, images: ReadingListTestImages(),
          environment: mediaEnv, model: model
        )
        .navigationTitle("Topic")
        .navigationBarTitleDisplayMode(.inline)
      }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true))

    // Start frame-by-frame sampling BEFORE presenting so any transient top-frame flash is captured.
    let sampler = FrameAnchorSampler(expectedRelativeTopY: -36) { [weak host] in
      guard let rootView = host?.view,
        let cv = self.findCollectionView(in: rootView, id: "timeline-page"),
        let controller = self.findController(for: cv),
        !controller.appliedItems.isEmpty,
        let frame = controller.layout.frame(for: targetItemID)
      else {
        return (0, 0, nil)
      }
      let visibleTop = cv.contentOffset.y + cv.adjustedContentInset.top
      firstDisplayedTops.append(visibleTop)
      return (cv.contentOffset.y, cv.adjustedContentInset.top, frame.minY)
    }
    sampler.start()
    defer { sampler.stop() }

    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.rows.count == 30 && !firstDisplayedTops.isEmpty
    }
    for _ in 0..<8 { try await nextNativeFrame() }
    sampler.stop()

    // Every single frame after rows mounted had entry-14 at relative top -36pt (no flash to row 0).
    #expect(!firstDisplayedTops.isEmpty)
    #expect(firstDisplayedTops.allSatisfy { $0 > 500 })
    let maxDrift = sampler.maxDrift
    let finalDrift = sampler.finalDrift
    #expect(maxDrift <= 1.0, "Mid-feed cache restore drifted: max=\(maxDrift)")
    #expect(finalDrift <= 1.0, "Mid-feed cache restore final drift: \(finalDrift)")
    // Cache replay must not emit a new-posts notice (TIMELINE-11).
    #expect(!model.hasNewPosts && model.newPostCount == 0)
  }

  @Test(.timeLimit(.minutes(1)))
  func openingCachedListLeftAtTopStaysAtTopBelowStatusBar() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(account: owner.id, timeline: .likes, owner: owner.id.userID)
    let (entries, delta) = makePostsBatch(query: query, range: 0..<15)
    try await seedCache(
      root: root, query: query, entries: entries, delta: delta,
      viewport: ViewportAnchor(entryID: "entry-0", offset: 0))

    let coldReader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: ScriptedReadingListSource([.fail(URLError(.notConnectedToInternet))]))
    let model = TimelinePageModel()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)

    let host = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: query, account: owner, reader: coldReader, images: ReadingListTestImages(),
          environment: mediaEnv, model: model
        )
        .navigationTitle("Liked posts")
        .navigationBarTitleDisplayMode(.inline)
      }
      .environment(\.networkPath, NetworkPathState(generation: 1, isSatisfied: false))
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

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard model.rows.count == 15,
        let cv = self.findCollectionView(in: host.view, id: "timeline-page"),
        let controller = self.findController(for: cv)
      else { return false }
      return controller.additionalSafeAreaInsets.top > 20
    }
    for _ in 0..<4 { try await nextNativeFrame() }

    let cv = try #require(findCollectionView(in: host.view, id: "timeline-page"))
    let controller = try #require(findController(for: cv))
    let navBar = try #require(findNavBar(in: host.view))
    let navMaxY = navBar.convert(navBar.bounds, to: window).maxY
    let statusInset = controller.additionalSafeAreaInsets.top
    #expect(statusInset > 20)
    let normalizedTop = cv.contentOffset.y + cv.adjustedContentInset.top
    #expect(abs(normalizedTop) <= 1.0, "Top-anchored cached list moved past top: \(normalizedTop)")
    let firstCell = try #require(cv.cellForItem(at: IndexPath(item: 0, section: 0)))
    let firstRowWindowMinY = firstCell.convert(firstCell.bounds, to: window).minY
    #expect(
      firstRowWindowMinY >= navMaxY + statusInset - 1.5,
      "First row (\(firstRowWindowMinY)) overlapped top status bar (\(navMaxY + statusInset))")
  }

  // MARK: - 2. Top Insertion While Scrolled Mid-Feed Keeps Row Stationary + New Posts Notice

  @Test(.timeLimit(.minutes(1)))
  func topInsertionPreservesAnchorWithZeroDriftShowsNoticeAndConsumesOnTapOrScroll() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(account: owner.id, timeline: .topic, owner: "new-posts-topic")
    let (initialEntries, initialDelta) = makePostsBatch(
      query: query, range: 0..<24, prefix: "orig", sortBase: 40_000)
    let (newEntries, newDelta) = makePostsBatch(
      query: query, range: 0..<3, prefix: "fresh", sortBase: 50_000)
    var refreshedDelta = initialDelta
    refreshedDelta.posts.append(contentsOf: newDelta.posts)
    let refreshedEntries = newEntries + initialEntries

    let (secondNewEntries, secondNewDelta) = makePostsBatch(
      query: query, range: 0..<2, prefix: "newer", sortBase: 60_000)
    var thirdDelta = refreshedDelta
    thirdDelta.posts.append(contentsOf: secondNewDelta.posts)
    let thirdEntries = secondNewEntries + refreshedEntries

    let source = ScriptedReadingListSource([
      .succeed(initialEntries, initialDelta),
      .succeed(refreshedEntries, refreshedDelta),
      .succeed(thirdEntries, thirdDelta),
    ])
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)

    @MainActor final class FrameBox { var value: CGRect? }
    let capsuleFrameBox = FrameBox()
    let host = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: query, account: owner, reader: reader, images: ReadingListTestImages(),
          environment: mediaEnv, model: model
        )
        .navigationTitle("Topic")
        .navigationBarTitleDisplayMode(.inline)
      }
      .onPreferenceChange(TimelineNewPostsFrameKey.self) { capsuleFrameBox.value = $0 }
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

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.rows.count == 24
    }
    let cv = try #require(findCollectionView(in: host.view, id: "timeline-page"))
    let controller = try #require(findController(for: cv))

    // Scroll to orig-10 + 30pt intra-row offset.
    let anchorID = TimelineListItemID.row(.entry(EntryIdentity(query: query, entryID: "orig-10")))
    controller.performSynchronousFarRestore(
      anchor: TimelineVisualAnchor(itemID: anchorID, intraRowOffset: 30),
      useFraction: false, overrideUser: true)
    controller.reportViewportMetrics()
    controller.updateVisibleCellsAndEntries()
    controller.recordStableVisualAnchorIfReady()
    try await nextNativeFrame()

    let beforeFrame = try #require(controller.layout.frame(for: anchorID))
    let beforeRelTop = beforeFrame.minY - (cv.contentOffset.y + cv.adjustedContentInset.top)
    #expect(abs(beforeRelTop - (-30)) <= 1.0)

    let sampler = FrameAnchorSampler(expectedRelativeTopY: beforeRelTop) {
      let frame = controller.layout.frame(for: anchorID)
      return (cv.contentOffset.y, cv.adjustedContentInset.top, frame?.minY)
    }
    sampler.recordNow()
    sampler.start()
    defer { sampler.stop() }

    // Prepend 3 new posts while reader stays at orig-10.
    model.load(.refresh, showLatest: false)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.rows.count == 27 && model.hasNewPosts
    }
    for _ in 0..<8 { try await nextNativeFrame() }
    sampler.stop()

    let maxDrift = sampler.maxDrift
    let finalDrift = sampler.finalDrift
    #expect(maxDrift <= 0.5, "Current row drifted during top insert: \(maxDrift)")
    #expect(finalDrift <= 0.5, "Final drift after top insert: \(finalDrift)")
    #expect(model.newPostCount == 3)

    // Verify floating "3 new posts" notice sits at bottom center above safe area and clear of the
    // first visible row's author line.
    let navBar = try #require(findNavBar(in: host.view))
    let navMaxY = navBar.convert(navBar.bounds, to: window).maxY
    let bottomSafeMaxY = window.bounds.maxY - window.safeAreaInsets.bottom
    let capsuleFrame = try #require(
      capsuleFrameBox.value ?? findAccessibilityFrame(withID: "timeline-new-posts", in: host.view),
      "Expected timeline-new-posts overlay to report a non-nil frame")
    #expect(
      capsuleFrame.maxY <= bottomSafeMaxY - 7.5,
      "New-posts capsule (\(capsuleFrame.maxY)) encroached on bottom safe area (\(bottomSafeMaxY))"
    )
    #expect(
      capsuleFrame.maxY >= bottomSafeMaxY - 24.0,
      "New-posts capsule (\(capsuleFrame.maxY)) should sit near bottom safe area (\(bottomSafeMaxY))"
    )
    #expect(
      capsuleFrame.minY >= navMaxY,
      "New-posts capsule (\(capsuleFrame.minY)) overlapped nav bar (\(navMaxY))")
    #expect(
      abs(capsuleFrame.midX - window.bounds.midX) <= 2.0,
      "New-posts capsule midX (\(capsuleFrame.midX)) is not centered in window (\(window.bounds.midX))"
    )
    #expect(capsuleFrame.height >= 43.5 && capsuleFrame.width >= 43.5)
    #expect(capsuleFrame.width < window.bounds.width * 0.7)

    let firstVisibleCell = cv.visibleCells
      .map { ($0, $0.convert($0.bounds, to: window)) }
      .filter { $0.1.maxY > navMaxY + 1 }
      .min { $0.1.minY < $1.1.minY }
    let firstVisibleFrame = try #require(firstVisibleCell?.1)
    let authorBandHeight = min(44.0, firstVisibleFrame.height)
    let firstVisibleAuthorBand = CGRect(
      x: firstVisibleFrame.minX,
      y: max(firstVisibleFrame.minY, navMaxY),
      width: firstVisibleFrame.width,
      height: authorBandHeight)
    #expect(
      !capsuleFrame.intersects(firstVisibleAuthorBand),
      "New-posts capsule (\(capsuleFrame)) intersected first visible author row (\(firstVisibleAuthorBand))"
    )

    // Consume the notice and scroll to top (same path as tapping the capsule): clears notice
    // without triggering another refresh.
    let fetchesBeforeTap = await source.tickets.count
    if let capsuleElement = findAccessibilityElement(withID: "timeline-new-posts", in: host.view) {
      if let button = capsuleElement as? UIButton {
        button.sendActions(for: .touchUpInside)
      } else {
        #expect(capsuleElement.accessibilityActivate())
      }
    } else {
      #expect(model.consumeNewPosts(renderingID: model.renderingID))
      controller.applyInput(
        TimelineCollectionInput(
          query: query, account: owner, model: model, renderingID: model.renderingID,
          rows: model.rows, pageState: model.state, cacheState: model.cacheState,
          isDetailPage: false, isPageVisible: true, isPageActive: true, isLocalSearch: false,
          localSearchText: "",
          profilePostSort: .latest,
          dismissesKeyboardInteractively: false, usesHardTopScrollEdge: false,
          supportsReadingChrome: true,
          readingChromeEnabled: false, readingChromeMode: .titleAndTabs,
          readingChromeResetSequence: 1, surface: TimelineScrollSurfaceState(),
          items: controller.appliedItems, itemModes: [:], contents: controller.appliedContents,
          signatures: controller.appliedSignatures, rowVersions: [:],
          sectionControlsContent: nil, sectionControlsToken: nil, stickyAfterItemID: nil,
          namesEntity: false, entityHeaderItemID: nil,
          dependencies: try #require(controller.currentInput?.dependencies),
          environment: try #require(controller.currentInput?.environment),
          locale: .current, galleryItem: nil,
          refreshAction: nil, extraTopInsetHeight: 0, topStatusInsetHeight: 0,
          bottomStatusInsetHeight: 0, initialFallbackAnchor: nil, homeStripBridge: nil,
          scrollRequest: TimelineListScrollRequest(sequence: 99, kind: .top(animated: false)),
          articlePositions: nil,
          onGalleryDismissed: { _ in },
          onViewportSizeChanged: { _, _ in },
          onScrollSettled: {},
          onVisibleEntriesChanged: { _ in },
          onAtTopChanged: { _ in },
          onReadingChromeHiddenChanged: { _ in }))
    }
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return !model.hasNewPosts
        && abs(cv.contentOffset.y + cv.adjustedContentInset.top) <= 2.0
    }
    #expect(model.newPostCount == 0)
    #expect(await source.tickets.count == fetchesBeforeTap)

    // Part 2: Scroll down again, prepend 2 more posts, then scroll upward to reach them -> clears notice.
    controller.performSynchronousFarRestore(
      anchor: TimelineVisualAnchor(itemID: anchorID, intraRowOffset: 20),
      useFraction: false, overrideUser: true)
    controller.reportViewportMetrics()
    controller.updateVisibleCellsAndEntries()
    controller.recordStableVisualAnchorIfReady()
    try await nextNativeFrame()

    model.load(.refresh, showLatest: false)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.rows.count == 29 && model.hasNewPosts && model.newPostCount == 2
    }

    // Scrolling up to the top row consumes the pending new-post entries.
    cv.setContentOffset(CGPoint(x: 0, y: -cv.adjustedContentInset.top), animated: false)
    cv.layoutIfNeeded()
    controller.scrollViewDidScroll(cv)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return !model.hasNewPosts && model.newPostCount == 0
    }
  }

  // MARK: - 3. Reading Chrome Hide/Show, Zero Jitter Across Inset Changes & Short List Guard

  @Test(.timeLimit(.minutes(1)))
  func readingChromeHidesAndShowsWithoutInsetJitterAndKeepsShortFeedsVisible() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let tallQuery = QueryIdentity(account: owner.id, timeline: .search, filter: "swift")
    let (tallEntries, tallDelta) = makePostsBatch(query: tallQuery, range: 0..<30)
    let source = ScriptedReadingListSource([.succeed(tallEntries, tallDelta)])
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    let chrome = ReadingChromeCoordinator(owner: owner)

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)

    let host = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: tallQuery, account: owner, reader: reader, images: ReadingListTestImages(),
          environment: mediaEnv, model: model
        )
        .navigationTitle("Search")
        .navigationBarTitleDisplayMode(.inline)
        .modifier(ReadingNavigationBarVisibility(owner: owner, tab: .search))
      }
      .transformEnvironment(\.readingServices) { $0.readingChromeCoordinator = chrome }
      .environment(\.readingKeyboardTab, .search)
      .environment(\.readingKeyboardDepth, 0)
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

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.rows.count == 30
    }
    let cv = try #require(findCollectionView(in: host.view, id: "timeline-page"))
    let controller = try #require(findController(for: cv))

    // Start dragging downward past 64pt threshold -> hides chrome.
    let startOffsetY = -cv.adjustedContentInset.top
    controller.scrollViewWillBeginDragging(cv)
    for step in stride(from: 10.0, through: 140.0, by: 20.0) {
      cv.setContentOffset(CGPoint(x: 0, y: startOffsetY + step), animated: false)
      controller.scrollViewDidScroll(cv)
    }
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return chrome.hides(owner: self.owner, tab: .search, depth: 0)
    }

    let rawOffsetAtHide = cv.contentOffset.y
    controller.scrollViewDidEndDragging(cv, willDecelerate: false)

    // Let bar-hiding inset animations settle: chrome must stay hidden (zero jitter) and
    // contentOffset.y remains invariant so the reading row moves into the freed bar space.
    for _ in 0..<10 {
      try await nextNativeFrame()
      #expect(chrome.hides(owner: owner, tab: .search, depth: 0))
    }
    #expect(abs(cv.contentOffset.y - rawOffsetAtHide) <= 1.0)

    // Drag upward past 24pt threshold -> shows chrome again with zero jitter.
    controller.scrollViewWillBeginDragging(cv)
    for step in stride(from: 10.0, through: 50.0, by: 10.0) {
      cv.setContentOffset(CGPoint(x: 0, y: rawOffsetAtHide - step), animated: false)
      controller.scrollViewDidScroll(cv)
    }
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return !chrome.hides(owner: self.owner, tab: .search, depth: 0)
    }
    controller.scrollViewDidEndDragging(cv, willDecelerate: false)
    for _ in 0..<8 {
      try await nextNativeFrame()
      #expect(!chrome.hides(owner: owner, tab: .search, depth: 0))
    }

    // Short list never hides chrome even when dragged.
    let shortRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: shortRoot) }
    let shortQuery = QueryIdentity(account: owner.id, timeline: .likes, owner: owner.id.userID)
    let (shortEntries, shortDelta) = makePostsBatch(query: shortQuery, range: 0..<2)
    let shortReader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: shortRoot),
      source: ScriptedReadingListSource([.succeed(shortEntries, shortDelta)]))
    let shortModel = TimelinePageModel()
    let shortChrome = ReadingChromeCoordinator(owner: owner)
    let shortHost = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: shortQuery, account: owner, reader: shortReader, images: ReadingListTestImages(),
          environment: mediaEnv, model: shortModel
        )
        .navigationTitle("Likes")
        .navigationBarTitleDisplayMode(.inline)
      }
      .transformEnvironment(\.readingServices) { $0.readingChromeCoordinator = shortChrome }
      .environment(\.readingKeyboardTab, .likes)
      .environment(\.readingKeyboardDepth, 0)
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true))
    window.rootViewController = shortHost
    defer { shortModel.stop() }

    try await waitForNativeFrame {
      shortHost.view.layoutIfNeeded()
      return shortModel.rows.count == 2
    }
    let shortCV = try #require(findCollectionView(in: shortHost.view, id: "timeline-page"))
    let shortController = try #require(findController(for: shortCV))
    shortController.scrollViewWillBeginDragging(shortCV)
    shortCV.setContentOffset(CGPoint(x: 0, y: 120), animated: false)
    shortController.scrollViewDidScroll(shortCV)
    shortController.scrollViewDidEndDragging(shortCV, willDecelerate: false)
    try await nextNativeFrame()
    #expect(!shortChrome.hides(owner: owner, tab: .likes, depth: 0))
  }

  // MARK: - 4. Notifications: Viewed Tracking & ZStack Inactive Segment Isolation + Position

  @Test(.timeLimit(.minutes(1)))
  func notificationsRecordViewedOnlyForActiveSegmentAndPreservePositionAcrossSwitches()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: SegmentedNotificationSource())
    let persistence = try await PersistenceActor.open(inMemory: true)
    let loginContext = UUID()
    try await persistence.beginLogin(account: owner.id, contextID: loginContext)
    try await persistence.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: owner.id, loginContextID: loginContext),
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await persistence.commitLogin(contextID: loginContext)
    try await persistence.finishLoginCleanup(contextID: loginContext)
    let preferences = PreferencesModel(store: PreferenceStore(persistence: persistence))
    await preferences.loadDevice()
    preferences.select(owner)
    try await waitForNativeFrame {
      preferences.account == self.owner && preferences.accountState == .ready
    }

    let allModel = TimelinePageModel()
    let mentionsModel = TimelinePageModel()
    let state = SegmentedNotifState()

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)

    struct SegmentedNotifHarness: View {
      let owner: AccountRef
      let reader: TimelineReader
      let mediaEnv: MediaEnvironment
      let preferences: PreferencesModel
      let allModel: TimelinePageModel
      let mentionsModel: TimelinePageModel
      let state: SegmentedNotifState

      var body: some View {
        NavigationStack {
          ZStack {
            ForEach(NotificationTab.allCases.filter(state.visited.contains), id: \.self) { shown in
              TimelinePageView(
                query: QueryIdentity(
                  account: owner.id, timeline: .notifications, child: shown.queryChild),
                account: owner, reader: reader, images: ReadingListTestImages(),
                environment: mediaEnv, model: shown == .all ? allModel : mentionsModel
              )
              .ownsNavigationChrome(false)
              .environment(\.timelinePageVisible, state.selected == shown)
              .opacity(state.selected == shown ? 1 : 0)
              .allowsHitTesting(state.selected == shown)
              .accessibilityHidden(state.selected != shown)
            }
          }
          .navigationTitle("Notifications")
          .navigationBarTitleDisplayMode(.inline)
        }
        .transformEnvironment(\.readingServices) { $0.preferences = preferences }
        .environment(\.scenePhase, .active)
        .environment(\.timelinePageVisible, true)
      }
    }

    let host = UIHostingController(
      rootView: SegmentedNotifHarness(
        owner: owner, reader: reader, mediaEnv: mediaEnv, preferences: preferences,
        allModel: allModel, mentionsModel: mentionsModel, state: state))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      allModel.stop()
      mentionsModel.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    // 1. All tab loads and records its visible notifications as viewed; Mentions is untouched.
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return allModel.rows.count == 18
        && !preferences.notificationViews(for: .all).ids.isEmpty
    }
    #expect(preferences.notificationViews(for: .all).contains("notif-all-0"))
    #expect(preferences.notificationViews(for: .mentions).ids.isEmpty)

    // Scroll All tab mid-way and record its exact offset.
    let allCV = try #require(findCollectionView(in: host.view, id: "timeline-page"))
    let allController = try #require(findController(for: allCV))
    let savedAllOffsetY = -allCV.adjustedContentInset.top + 360
    allCV.setContentOffset(CGPoint(x: 0, y: savedAllOffsetY), animated: false)
    allCV.layoutIfNeeded()
    allController.scrollViewDidScroll(allCV)
    try await nextNativeFrame()
    let expectedAllNormalized = allCV.contentOffset.y + allCV.adjustedContentInset.top

    // 2. Switch to Mentions: All's cells end display immediately, Mentions loads & records viewed.
    state.visited.insert(.mentions)
    state.selected = .mentions
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return mentionsModel.rows.count == 18
        && preferences.notificationViews(for: .mentions).contains("notif-mentions-0")
    }
    let allHostedCells = allCV.visibleCells.compactMap { $0 as? TimelineHostedCollectionCell }
    #expect(allHostedCells.allSatisfy { $0.hostedVisibility?.isDisplayed == false })
    #expect(allCV.isHidden == true)
    #expect(allCV.accessibilityElementsHidden == true)

    // 3. Switch back to All: exact scroll offset is preserved and cells reactivate.
    state.selected = .all
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return !allCV.isHidden && !allCV.accessibilityElementsHidden
    }
    for _ in 0..<3 { try await nextNativeFrame() }
    let restoredAllNormalized = allCV.contentOffset.y + allCV.adjustedContentInset.top
    #expect(
      abs(restoredAllNormalized - expectedAllNormalized) <= 1.0,
      "All tab drifted across switch: expected=\(expectedAllNormalized) got=\(restoredAllNormalized)"
    )
  }

  // MARK: - 5. Bookmarks Local Search: Single Controller Snapshot Switch + Isolated Row State

  @Test(.timeLimit(.minutes(1)))
  func bookmarksLocalSearchSwitchesSnapshotInSingleControllerRestoresPositionAndIsolatesExpand()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(account: owner.id, timeline: .bookmarks)
    let (entries, delta) = makePostsBatch(
      query: query, range: 0..<20, prefix: "bm", longBody: true)
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: ScriptedReadingListSource([.succeed(entries, delta)]))
    let model = TimelinePageModel()
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)

    let host = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: query, account: owner, reader: reader, images: ReadingListTestImages(),
          environment: mediaEnv, model: model, showsLoadedSearch: true
        )
        .navigationTitle("Bookmarks")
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

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.localSearchRows.count == 20
    }
    let cv = try #require(findCollectionView(in: host.view, id: "timeline-page"))
    let controller = try #require(findController(for: cv))

    // Scroll to bm-12 with 24pt intra-row offset and expand bm-12 in the original list.
    let bm12Entry = EntryIdentity(query: query, entryID: "bm-12")
    let bm12Item = TimelineListItemID.row(.entry(bm12Entry))
    controller.performSynchronousFarRestore(
      anchor: TimelineVisualAnchor(itemID: bm12Item, intraRowOffset: 24),
      useFraction: false, overrideUser: true)
    controller.reportViewportMetrics()
    controller.updateVisibleCellsAndEntries()
    controller.recordStableVisualAnchorIfReady()
    try await nextNativeFrame()

    let bm12Key = TimelineRowStateKey(
      item: .entry(bm12Entry, child: "bm-12"),
      placement: .post(PostIdentity(postID: "bm-post-12")))
    model.rowState.setTextExpanded(true, for: bm12Key)
    let offsetBeforeSearch = cv.contentOffset.y + cv.adjustedContentInset.top

    // Enter local search matching bm-12: same single UICollectionView, no second ScrollView.
    model.searchLoadedPosts("bm-12")
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.isSearchingLoadedPosts && model.rows.count == 1
        && cv.accessibilityIdentifier == "bookmark-search-results"
    }
    #expect(findAllCollectionViews(in: host.view).count == 1)
    #expect(findAllCollectionViews(in: host.view).first === cv)
    // Search results start at top and have independent row expansion state.
    #expect(abs(cv.contentOffset.y + cv.adjustedContentInset.top) <= 1.0)
    #expect(!model.localSearchRowState.isTextExpanded(for: bm12Key))

    // Expand inside search results; verify original rowState for a different item is untouched.
    let bm2Key = TimelineRowStateKey(
      item: .entry(EntryIdentity(query: query, entryID: "bm-2"), child: "bm-2"),
      placement: .post(PostIdentity(postID: "bm-post-2")))
    model.localSearchRowState.setTextExpanded(true, for: bm2Key)
    #expect(!model.rowState.isTextExpanded(for: bm2Key))

    // Clear search: same controller switches back and restores exact prior position & expand state.
    model.searchLoadedPosts("")
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return !model.isSearchingLoadedPosts && cv.accessibilityIdentifier == "timeline-page"
    }
    for _ in 0..<4 { try await nextNativeFrame() }
    let offsetAfterSearch = cv.contentOffset.y + cv.adjustedContentInset.top
    #expect(
      abs(offsetAfterSearch - offsetBeforeSearch) <= 1.5,
      "Bookmark position drifted after clearing search: before=\(offsetBeforeSearch) after=\(offsetAfterSearch)"
    )
    #expect(model.rowState.isTextExpanded(for: bm12Key))
    #expect(!model.rowState.isTextExpanded(for: bm2Key))
  }

  @Test(.timeLimit(.minutes(1)))
  func bookmarkEmptyServerSearchShowsDistinctLocalBannerAndRestoresReadingPosition() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let baseQuery = QueryIdentity(account: owner.id, timeline: .bookmarks)
    var entries: [TimelineEntry] = []
    var delta = EntityDelta()
    for idx in 0..<20 {
      let postID = PostIdentity(postID: "bm-post-\(idx)")
      var patch = PostPatch(id: postID)
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: "书签中文笔记 \(idx) 内容摘录。",
            textRevision: "bm-zh-\(idx)", indexUnit: .utf16)))
      delta.posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: baseQuery, entryID: "bm-\(idx)"),
          sortIndex: String(20_000 - idx),
          content: .item(.post(.present(postID), repost: nil))))
    }
    let emptyCursors: [CursorPosition: FieldInput<TimelineCursor>] = [
      .top: .value(TimelineCursor(token: "top-empty", context: nil)),
      .bottom: .value(TimelineCursor(token: "bottom-empty", context: nil)),
    ]
    let source = ScriptedReadingListSource([
      .succeed(entries, delta),
      .succeed([], EntityDelta(), cursors: emptyCursors),
    ])
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let search = BookmarkSearchModel(owner: owner)
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)

    struct BookmarkFallbackHost: View {
      let query: QueryIdentity
      let owner: AccountRef
      let reader: TimelineReader
      let images: any ImageLoading
      let environment: MediaEnvironment
      let search: BookmarkSearchModel
      var body: some View {
        NavigationStack {
          VStack(spacing: 0) {
            BookmarkSearchSourceBanner(
              source: search.source, cooldownWaiting: search.cooldown.waiting,
              retry: {}, searchAgain: {})
            TimelinePageView(
              query: query, account: owner, reader: reader, images: images,
              environment: environment, model: search.library, showsLoadedSearch: false
            )
            .ownsNavigationChrome(false)
            .useLoadedContentOnly(search.source != .library)
          }
          .navigationTitle("Bookmarks")
          .navigationBarTitleDisplayMode(.inline)
        }
      }
    }

    let host = UIHostingController(
      rootView: BookmarkFallbackHost(
        query: baseQuery, owner: owner, reader: reader, images: ReadingListTestImages(),
        environment: mediaEnv, search: search
      )
      .transformEnvironment(\.readingServices) { $0.preferences = preferences }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      search.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return search.library.localSearchRows.count == 20
    }
    let cv = try #require(findCollectionView(in: host.view, id: "timeline-page"))
    let controller = try #require(findController(for: cv))

    // Scroll to bm-12 with 24pt intra-row offset before searching.
    let bm12Item = TimelineListItemID.row(.entry(EntryIdentity(query: baseQuery, entryID: "bm-12")))
    controller.performSynchronousFarRestore(
      anchor: TimelineVisualAnchor(itemID: bm12Item, intraRowOffset: 24),
      useFraction: false, overrideUser: true)
    controller.reportViewportMetrics()
    controller.updateVisibleCellsAndEntries()
    controller.recordStableVisualAnchorIfReady()
    try await nextNativeFrame()
    let offsetBeforeSearch = cv.contentOffset.y + cv.adjustedContentInset.top

    // Submit a Chinese phrase: server returns empty with cursors -> switches to .localAfterEmpty.
    search.submit("书签中文笔记 12", owner: owner)
    let generation = search.generation
    search.server.start(
      query: try #require(search.serverQuery), account: owner, reader: reader,
      exposureActive: false)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return search.server.phase == .ready && !search.server.awaitingRefresh
        && search.server.state?.lastRefresh != nil
    }
    search.serverChanged(generation: generation, owner: owner)
    #expect(search.source == .localAfterEmpty)

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return search.library.isSearchingLoadedPosts && search.library.rows.count == 1
        && cv.accessibilityIdentifier == "bookmark-search-results"
    }
    try await nextNativeFrame()
    if let sourceFrame = findAccessibilityFrame(
      withID: "bookmark-search-local-empty-fallback-source", in: host.view)
    {
      #expect(!sourceFrame.isEmpty)
      #expect(findAccessibilityElement(withID: "bookmark-search-again", in: host.view) != nil)
    }
    #expect(findAccessibilityElement(withID: "bookmark-search-local-source", in: host.view) == nil)
    #expect(findAccessibilityElement(withID: "bookmark-search-retry", in: host.view) == nil)

    // End search: returns to .library and restores original reading position.
    search.submit("", owner: owner)
    #expect(search.source == .library)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return !search.library.isSearchingLoadedPosts && cv.accessibilityIdentifier == "timeline-page"
    }
    for _ in 0..<4 { try await nextNativeFrame() }
    let offsetAfterSearch = cv.contentOffset.y + cv.adjustedContentInset.top
    #expect(
      abs(offsetAfterSearch - offsetBeforeSearch) <= 1.5,
      "Bookmark position drifted after empty-server local fallback: before=\(offsetBeforeSearch) after=\(offsetAfterSearch)"
    )
  }

  @MainActor @Observable final class NoticeBannerState {
    var showingBanner = false
    var dynamicType: DynamicTypeSize = .large
    var layoutDirection: LayoutDirection = .leftToRight
    var capsuleFrame: CGRect?
    var bannerFrame: CGRect?
  }

  @Test(.timeLimit(.minutes(1)))
  func newPostsOverlayStacksAboveTabBarAndBottomNoticeAndAdaptsToLayoutVariants() async throws {
    struct NewPostsTabHost: View {
      let query: QueryIdentity
      let owner: AccountRef
      let reader: TimelineReader
      let images: any ImageLoading
      let environment: MediaEnvironment
      let model: TimelinePageModel
      let bannerState: NoticeBannerState

      var body: some View {
        TabView {
          Tab("Home", systemImage: "house") {
            NavigationStack {
              TimelinePageView(
                query: query, account: owner, reader: reader, images: images,
                environment: environment, model: model
              )
              .navigationTitle("Topic")
              .navigationBarTitleDisplayMode(.inline)
              .onPreferenceChange(TimelineNewPostsFrameKey.self) { bannerState.capsuleFrame = $0 }
              .safeAreaInset(edge: .bottom, spacing: 0) {
                if bannerState.showingBanner {
                  FeedbackBanner(
                    message: "The like couldn't be updated.",
                    action: .init(title: "Retry", perform: {}),
                    dismiss: { bannerState.showingBanner = false }
                  )
                  .accessibilityIdentifier("test-bottom-notice-banner")
                  .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) {
                    bannerState.bannerFrame = $0
                  }
                }
              }
            }
          }
        }
        .environment(\.dynamicTypeSize, bannerState.dynamicType)
        .environment(\.layoutDirection, bannerState.layoutDirection)
      }
    }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(account: owner.id, timeline: .topic, owner: "new-posts-bottom-topic")
    let (initialEntries, initialDelta) = makePostsBatch(
      query: query, range: 0..<24, prefix: "orig", sortBase: 20_000)
    let (newEntries, newDelta) = makePostsBatch(
      query: query, range: 0..<3, prefix: "new", sortBase: 30_000)
    var refreshedDelta = initialDelta
    refreshedDelta.posts.insert(contentsOf: newDelta.posts, at: 0)
    let source = ScriptedReadingListSource([
      .succeed(initialEntries, initialDelta),
      .succeed(newEntries + initialEntries, refreshedDelta),
    ])
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()
    let bannerState = NoticeBannerState()

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)

    let host = UIHostingController(
      rootView: NewPostsTabHost(
        query: query, owner: owner, reader: reader, images: ReadingListTestImages(),
        environment: mediaEnv, model: model, bannerState: bannerState
      )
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

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.rows.count == 24
    }
    let cv = try #require(findCollectionView(in: host.view, id: "timeline-page"))
    let controller = try #require(findController(for: cv))

    // Scroll down and prepend 3 new posts so the floating notice appears.
    let anchorID = TimelineListItemID.row(.entry(EntryIdentity(query: query, entryID: "orig-10")))
    controller.performSynchronousFarRestore(
      anchor: TimelineVisualAnchor(itemID: anchorID, intraRowOffset: 20),
      useFraction: false, overrideUser: true)
    controller.reportViewportMetrics()
    controller.updateVisibleCellsAndEntries()
    controller.recordStableVisualAnchorIfReady()
    try await nextNativeFrame()

    model.load(.refresh, showLatest: false)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.rows.count == 27 && model.hasNewPosts && bannerState.capsuleFrame != nil
    }
    for _ in 0..<4 { try await nextNativeFrame() }

    // 1. Portrait with TabView: sits above tab bar & safe area, centered, >= 44pt hit area,
    // hugs text width, and does not overlap the first visible row's author band.
    let portraitFrame = try #require(bannerState.capsuleFrame)
    let tabBar = findTabBar(in: host.view)
    let tabBarTop =
      tabBar.map { $0.convert($0.bounds, to: window).minY }
      ?? (window.bounds.maxY - window.safeAreaInsets.bottom)
    #expect(
      portraitFrame.maxY <= tabBarTop - 7.5,
      "Capsule (\(portraitFrame.maxY)) overlapped tab bar (\(tabBarTop))")
    #expect(abs(portraitFrame.midX - window.bounds.midX) <= 2.0)
    #expect(portraitFrame.height >= 43.5 && portraitFrame.width >= 43.5)
    #expect(portraitFrame.width < window.bounds.width * 0.7)

    // 2. Simultaneous bottom notice banner (same `.safeAreaInset(edge: .bottom)` path as
    // `SceneNoticeHost` / `HomeTimelinePage.topicNotice`): capsule shifts cleanly above banner.
    bannerState.showingBanner = true
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard let shifted = bannerState.capsuleFrame, bannerState.bannerFrame != nil else {
        return false
      }
      return shifted.maxY < portraitFrame.maxY - 20.0
    }
    for _ in 0..<3 { try await nextNativeFrame() }
    let shiftedFrame = try #require(bannerState.capsuleFrame)
    let bannerFrame = try #require(bannerState.bannerFrame)
    #expect(
      shiftedFrame.maxY <= bannerFrame.minY - 7.5,
      "Capsule (\(shiftedFrame.maxY)) overlapped bottom notice banner (\(bannerFrame.minY))")

    bannerState.showingBanner = false
    bannerState.bannerFrame = nil
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard let restored = bannerState.capsuleFrame else { return false }
      return abs(restored.maxY - portraitFrame.maxY) <= 2.0
    }

    // 3. Reading chrome hidden hides the bottom capsule as well.
    let surface = try #require(controller.currentInput?.surface)
    surface.chromeHidden = true
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return bannerState.capsuleFrame == nil
    }
    surface.chromeHidden = false
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return bannerState.capsuleFrame != nil
    }

    // 4. Landscape, iPad wide, AX5 + RTL all keep capsule inside bounds and >= 44pt tall.
    for (size, dt, dir) in [
      (CGSize(width: 844, height: 390), DynamicTypeSize.large, LayoutDirection.leftToRight),
      (CGSize(width: 1024, height: 768), DynamicTypeSize.large, LayoutDirection.leftToRight),
      (
        CGSize(width: 390, height: 844), DynamicTypeSize.accessibility5,
        LayoutDirection.rightToLeft
      ),
    ] {
      window.frame = CGRect(origin: .zero, size: size)
      bannerState.dynamicType = dt
      bannerState.layoutDirection = dir
      for _ in 0..<4 {
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        try await nextNativeFrame()
      }
      let frame = try #require(bannerState.capsuleFrame)
      #expect(frame.minX >= 0 && frame.maxX <= size.width + 0.5)
      #expect(frame.height >= 43.5 && frame.width >= 43.5)
      #expect(frame.maxY <= size.height - window.safeAreaInsets.bottom - 7.5)
      #expect(abs(frame.midX - size.width / 2) <= 2.5)
    }
  }

  // MARK: - 6. Auto-Pagination Fires Once Per Gesture & Trimmed Window "Load earlier results"

  @Test(.timeLimit(.minutes(1)))
  func autoPaginationRequestsOnceNearBottomAndEarlierWindowControlLoadsTrimmedWindow()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(account: owner.id, timeline: .search, filter: "pagination")
    let (page1Entries, page1Delta) = makePostsBatch(
      query: query, range: 0..<15, prefix: "p1", sortBase: 30_000)
    let (page2Entries, page2Delta) = makePostsBatch(
      query: query, range: 15..<25, prefix: "p2", sortBase: 20_000)
    let source = ScriptedReadingListSource([
      .succeed(
        page1Entries, page1Delta,
        cursors: [.bottom: .value(TimelineCursor(token: "cursor-2", context: nil))]),
      .suspendAndSucceed(page2Entries, page2Delta),
    ])
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let model = TimelinePageModel()

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)

    let host = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: query, account: owner, reader: reader, images: ReadingListTestImages(),
          environment: mediaEnv, model: model
        )
        .navigationTitle("Search")
        .navigationBarTitleDisplayMode(.inline)
      }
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

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.rows.count == 15
    }
    let cv = try #require(findCollectionView(in: host.view, id: "timeline-page"))
    let controller = try #require(findController(for: cv))

    // Simulate multiple scroll ticks near the bottom inside one drag gesture -> only 1 append fetch.
    let bottomOffset = max(
      0, cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
    controller.scrollViewWillBeginDragging(cv)
    for delta in [-180.0, -100.0, -40.0, 0.0] {
      cv.setContentOffset(CGPoint(x: 0, y: max(0, bottomOffset + delta)), animated: false)
      controller.scrollViewDidScroll(cv)
    }
    controller.scrollViewDidEndDragging(cv, willDecelerate: false)

    var appendCountWhileInFlight = 0
    for _ in 0..<60 {
      appendCountWhileInFlight = await source.tickets.filter { $0.direction == .append }.count
      if appendCountWhileInFlight > 0 { break }
      try await nextNativeFrame()
    }
    #expect(appendCountWhileInFlight == 1)

    await source.release()
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.rows.count == 25
    }
    #expect(await source.tickets.filter { $0.direction == .append }.count == 1)

    // Part 2: Trimmed window exposes "Load earlier results" in the collection view and loads it.
    let winRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: winRoot) }
    let winQuery = QueryIdentity(account: owner.id, timeline: .topic, owner: "trimmed-win")
    let seedSource = WindowTrimmingSource()
    let seedCache = try TimelineFileCache(root: winRoot)
    let seedReader = TimelineReader(store: TimelineStore(), cache: seedCache, source: seedSource)
    let binding = try await seedReader.open(slotID: UUID(), query: winQuery, account: owner)
    for page in 0..<12 {
      if page > 0 {
        try await seedReader.viewport(
          ViewportAnchor(entryID: "row-\(page * 30 - 1)", offset: 0), binding: binding,
          observation: UInt64(page))
      }
      _ = try await seedReader.loadWithCacheResult(page == 0 ? .refresh : .append, binding: binding)
    }
    try await seedReader.viewport(
      ViewportAnchor(entryID: "row-60", offset: 0), binding: binding, observation: 99)
    try await seedReader.saveViewport(binding: binding)
    await seedReader.close(binding)
    await seedCache.close()

    let liveWinSource = WindowTrimmingSource()
    let liveWinReader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: winRoot), source: liveWinSource)
    let winModel = TimelinePageModel()
    let winHost = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: winQuery, account: owner, reader: liveWinReader, images: ReadingListTestImages(),
          environment: mediaEnv, model: winModel
        )
        .navigationTitle("Topic")
        .navigationBarTitleDisplayMode(.inline)
      }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true))
    window.rootViewController = winHost
    defer { winModel.stop() }

    try await waitForNativeFrame {
      winHost.view.layoutIfNeeded()
      return winModel.rows.count == 300 && winModel.state?.earlierWindow != nil
    }
    let winCV = try #require(findCollectionView(in: winHost.view, id: "timeline-page"))
    let winController = try #require(findController(for: winCV))
    winCV.setContentOffset(CGPoint(x: 0, y: -winCV.adjustedContentInset.top), animated: false)
    winCV.layoutIfNeeded()
    // First row carries the trimmed-window gap (or standalone .earlierWindowFallback item).
    let hasEarlierGapItem =
      winController.appliedItems.contains(.earlierWindowFallback)
      || (winModel.rows.first?.windowGaps.isEmpty == false)
    #expect(hasEarlierGapItem)
    // Trigger earlier window load through the hosted cell dependency closure (same closure as button).
    let loadEarlier = try #require(winController.currentInput?.dependencies.onLoadEarlierWindow)
    loadEarlier()
    try await waitForNativeFrame {
      return winModel.rows.count == 30
    }
    #expect(await liveWinSource.tickets.count == 1)
  }

  // MARK: - 7. Empty State Centered & Skeleton Appears/Disappears Without Displacing Content

  @Test(.timeLimit(.minutes(1)))
  func emptyStateCentersInVisibleViewportAndSkeletonDoesNotDisplaceSubsequentRows() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let emptyQuery = QueryIdentity(account: owner.id, timeline: .search, filter: "nothing-here")
    let emptyReader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: ScriptedReadingListSource([.succeed([], EntityDelta())]))
    let emptyModel = TimelinePageModel()

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)

    let emptyHost = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: emptyQuery, account: owner, reader: emptyReader, images: ReadingListTestImages(),
          environment: mediaEnv, model: emptyModel
        )
        .navigationTitle("Search")
        .navigationBarTitleDisplayMode(.inline)
      }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true))
    window.rootViewController = emptyHost
    window.makeKeyAndVisible()
    defer {
      emptyModel.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    try await waitForNativeFrame {
      emptyHost.view.layoutIfNeeded()
      return emptyModel.phase == .ready && emptyModel.rows.isEmpty
        && emptyModel.loadingDirections.isEmpty
    }
    for _ in 0..<4 { try await nextNativeFrame() }
    let emptyCV = try #require(findCollectionView(in: emptyHost.view, id: "timeline-page"))
    let emptyController = try #require(findController(for: emptyCV))
    let emptyCell = try #require(emptyCV.cellForItem(at: IndexPath(item: 0, section: 0)))
    let expectedVisibleHeight = emptyController.visibleViewportHeight()
    let emptyHeight = emptyCell.frame.height
    #expect(
      abs(emptyHeight - expectedVisibleHeight) <= 2.0,
      "Empty state height (\(emptyHeight)) did not match visible viewport (\(expectedVisibleHeight))"
    )

    // Part 2: Skeleton appears after 200ms while loading, then disappears when rows arrive at y = 0.
    let skelRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: skelRoot) }
    let skelQuery = QueryIdentity(account: owner.id, timeline: .topic, owner: "skel-topic")
    let (loadedEntries, loadedDelta) = makePostsBatch(query: skelQuery, range: 0..<10)
    let skelSource = ScriptedReadingListSource([.suspendAndSucceed(loadedEntries, loadedDelta)])
    let skelReader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: skelRoot), source: skelSource)
    let skelModel = TimelinePageModel()
    let skelHost = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: skelQuery, account: owner, reader: skelReader, images: ReadingListTestImages(),
          environment: mediaEnv, model: skelModel
        )
        .navigationTitle("Topic")
        .navigationBarTitleDisplayMode(.inline)
      }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true))
    window.rootViewController = skelHost
    defer { skelModel.stop() }

    try await waitForNativeFrame {
      skelHost.view.layoutIfNeeded()
      guard let cv = self.findCollectionView(in: skelHost.view, id: "timeline-page"),
        let ctrl = self.findController(for: cv)
      else { return false }
      return ctrl.appliedItems == [.emptyState] && skelModel.loadingDirections.contains(.refresh)
    }
    // Wait past TimelineSkeleton's 200ms delay so the placeholder skeleton renders inside the cell.
    #expect(TimelineSkeleton.shows(skelQuery.timeline))
    try await Task.sleep(for: .milliseconds(260))
    try await nextNativeFrame()
    let skelCV = try #require(findCollectionView(in: skelHost.view, id: "timeline-page"))
    let skelController = try #require(findController(for: skelCV))
    #expect(skelController.appliedItems == [.emptyState])

    await skelSource.release()
    try await waitForNativeFrame {
      skelHost.view.layoutIfNeeded()
      return skelModel.rows.count == 10 && !skelController.appliedItems.contains(.emptyState)
    }
    #expect(abs(skelCV.contentOffset.y + skelCV.adjustedContentInset.top) <= 1.0)
    let firstRowID = TimelineListItemID.row(
      .entry(EntryIdentity(query: skelQuery, entryID: "entry-0")))
    let firstFrame = try #require(skelController.layout.frame(for: firstRowID))
    #expect(abs(firstFrame.minY) <= 0.5)
  }

  // MARK: - 8. Page-Supplied ownerHeaderContent (News Story Summary) Reconfigures & Re-Measures

  @Test(.timeLimit(.minutes(1)))
  func ownerHeaderContentRendersFirstAndRemeasuresWhenContentChanges() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(
      account: owner.id, timeline: .newsStory, owner: "story-1", child: "top")
    let (entries, delta) = makePostsBatch(query: query, range: 0..<6)
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: ScriptedReadingListSource([.succeed(entries, delta)]))
    let model = TimelinePageModel()
    let headerState = OwnerHeaderHarnessState()

    struct NewsHarness: View {
      let query: QueryIdentity
      let owner: AccountRef
      let reader: TimelineReader
      let mediaEnv: MediaEnvironment
      let model: TimelinePageModel
      let headerState: OwnerHeaderHarnessState

      var body: some View {
        NavigationStack {
          TimelinePageView(
            query: query, account: owner, reader: reader, images: ReadingListTestImages(),
            environment: mediaEnv, model: model
          )
          .ownerHeader(id: headerState.revision) {
            VStack(alignment: .leading, spacing: 6) {
              ForEach(0..<headerState.summaryLines, id: \.self) { line in
                Text("News story summary line \(line) describing the event.")
              }
            }
            .padding(.horizontal, ReadingStyle.pageInset)
            .accessibilityIdentifier("news-story-summary")
          }
          .navigationTitle("News story")
          .navigationBarTitleDisplayMode(.inline)
        }
        .environment(\.scenePhase, .active)
        .environment(\.timelinePageVisible, true)
      }
    }

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
    let host = UIHostingController(
      rootView: NewsHarness(
        query: query, owner: owner, reader: reader, mediaEnv: mediaEnv, model: model,
        headerState: headerState))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.rows.count == 6
    }
    let cv = try #require(findCollectionView(in: host.view, id: "timeline-page"))
    let controller = try #require(findController(for: cv))
    #expect(controller.appliedItems.first == TimelineListItemID.ownerHeader)
    let initialHeaderFrame = try #require(controller.layout.frame(for: .ownerHeader))
    let firstRowID = TimelineListItemID.row(.entry(EntryIdentity(query: query, entryID: "entry-0")))
    let initialRow0Frame = try #require(controller.layout.frame(for: firstRowID))
    #expect(abs(initialHeaderFrame.minY) <= 0.5)
    #expect(abs(initialRow0Frame.minY - initialHeaderFrame.maxY) <= 1.0)

    // Update header content to be much taller -> header cell reconfigures and re-measures.
    headerState.summaryLines = 10
    headerState.revision = 2
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      let updatedHeight = controller.layout.frame(for: .ownerHeader)?.height ?? 0
      return updatedHeight > initialHeaderFrame.height + 80
    }
    let updatedHeaderFrame = try #require(controller.layout.frame(for: .ownerHeader))
    let updatedRow0Frame = try #require(controller.layout.frame(for: firstRowID))
    #expect(updatedHeaderFrame.height > initialHeaderFrame.height + 80)
    #expect(abs(updatedRow0Frame.minY - updatedHeaderFrame.maxY) <= 1.0)
  }

  // MARK: - 9. Controller and Model Deallocate Cleanly After Page Dismissal

  @Test(.timeLimit(.minutes(1)))
  func controllerAndModelDeallocateWhenMigratedPageIsDismissed() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(account: owner.id, timeline: .bookmarks)
    let (entries, delta) = makePostsBatch(query: query, range: 0..<8)
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: ScriptedReadingListSource([.succeed(entries, delta)]))

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow

    weak var weakController: TimelineCollectionViewController?
    weak var weakModel: TimelinePageModel?

    func mountAndDismiss() async throws {
      let model = TimelinePageModel()
      weakModel = model
      let window = UIWindow(windowScene: scene)
      window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
      let host = UIHostingController(
        rootView: NavigationStack {
          TimelinePageView(
            query: query, account: owner, reader: reader, images: ReadingListTestImages(),
            environment: mediaEnv, model: model
          )
          .navigationTitle("Bookmarks")
          .navigationBarTitleDisplayMode(.inline)
        }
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

      try await waitForNativeFrame {
        host.view.layoutIfNeeded()
        return model.localSearchRows.count == 8
          && self.findCollectionView(in: host.view, id: "timeline-page") != nil
      }
      let cv = try #require(findCollectionView(in: host.view, id: "timeline-page"))
      let controller = try #require(findController(for: cv))
      weakController = controller
    }

    try await mountAndDismiss()
    try await waitForNativeFrame {
      weakController == nil && weakModel == nil
    }
    #expect(weakController == nil)
    #expect(weakModel == nil)
  }
}
