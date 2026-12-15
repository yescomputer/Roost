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

private actor HeaderTestImages: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) throws -> LoadedImage { throw ImageLoadError.unavailable }
}

private actor HeaderScriptedSource: TimelineDataSource {
  private let handler: @Sendable (TimelineLoadTicket) async throws -> TimelineReadDelivery

  init(_ handler: @escaping @Sendable (TimelineLoadTicket) async throws -> TimelineReadDelivery) {
    self.handler = handler
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    try await handler(ticket)
  }

  func validate(_ lease: RequestLease) {}
  func release(_ lease: RequestLease) {}
}

private func makeDelivery(
  ticket: TimelineLoadTicket,
  entries: [TimelineEntry],
  delta: EntityDelta
) -> TimelineReadDelivery {
  let batch = NormalizedBatch(
    entities: delta,
    patch: TimelinePatch(
      query: ticket.binding.query, direction: ticket.direction,
      instructions: [.clear, .add(entries)]),
    issues: [])
  let lease = RequestLease(
    credential: CredentialRef(
      account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
    queryGeneration: ticket.generation)
  return TimelineReadDelivery(batch: batch, lease: lease, receivedAt: Date())
}

@MainActor @Observable private final class HeaderStickySectionState {
  var tab = 0
  var barsHidden = false
  var network = NetworkPathState(generation: 1, isSatisfied: true)
}

@MainActor @Observable private final class HeaderDynamicHeightState {
  var revision = 0
  var extraHeight: CGFloat = 0
}

@MainActor @Observable private final class HeaderEntityTitleProbe {
  var observed: String?
}

@MainActor @Observable private final class HeaderMediaGridState {
  var dynamicType: DynamicTypeSize = .large
}

@MainActor @Observable private final class HeaderProfileSortState {
  var sort: ProfileTimelineSort = .latest
}

@MainActor @Observable private final class HeaderMultiSegmentState {
  var selected = ProfileSection.posts
  var visited: Set<ProfileSection> = [.posts]
}

@MainActor @Observable private final class HeaderListDirectoryState {
  var showingMemberships = false
  var visitedMemberships = false
  var observedSavedSubtitle = false
}

@Suite(.serialized) @MainActor struct HeaderReadingCollectionAppTests {
  private let owner = AccountRef(id: AccountID(userID: "header-reader"), sessionGeneration: 1)
  private let mediaEnv = MediaEnvironment(
    isExpensive: false, isConstrained: false, isLowPower: false)

  private func findAllCollectionViews(in view: UIView) -> [UICollectionView] {
    let own = (view as? UICollectionView).map { [$0] } ?? []
    return own + view.subviews.flatMap(findAllCollectionViews)
  }

  private func findAccessibleTimelineCollectionViews(in view: UIView) -> [UICollectionView] {
    findAllCollectionViews(in: view).filter { cv in
      guard !cv.isHidden, !cv.accessibilityElementsHidden,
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

  private func findCollectionView(in view: UIView, id: String) -> UICollectionView? {
    findAllCollectionViews(in: view).first { !$0.isHidden && $0.accessibilityIdentifier == id }
  }

  private func findAllViews(in view: UIView, matching predicate: (UIView) -> Bool) -> [UIView] {
    var found: [UIView] = predicate(view) ? [view] : []
    for subview in view.subviews {
      found.append(contentsOf: findAllViews(in: subview, matching: predicate))
    }
    return found
  }

  private func findNavBar(in view: UIView) -> UINavigationBar? {
    if let bar = view as? UINavigationBar { return bar }
    return view.subviews.lazy.compactMap(findNavBar).first
  }

  private func findController(for cv: UICollectionView) -> TimelineCollectionViewController? {
    var responder: UIResponder? = cv.next
    while let current = responder {
      if let controller = current as? TimelineCollectionViewController { return controller }
      responder = current.next
    }
    return nil
  }

  private func makeProfileEntries(
    query: QueryIdentity,
    userID: String,
    name: String,
    bio: String,
    postCount: Int,
    pinnedIndex: Int? = nil,
    likesByIndex: [Int: Int] = [:],
    mediaIndices: Set<Int> = [],
    sensitiveIndices: Set<Int> = []
  ) -> ([TimelineEntry], EntityDelta) {
    var delta = EntityDelta()
    var userPatch = UserPatch(id: UserIdentity(userID: userID), fetchedAt: Date())
    userPatch.name = .value(name)
    userPatch.username = .value("ada_dev")
    userPatch.bio = .value(bio)
    userPatch.posts = .value(max(postCount, 1))
    userPatch.followers = .value(120)
    userPatch.following = .value(45)
    delta.users = [userPatch]

    var entries: [TimelineEntry] = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "profile-owner-\(userID)"),
        sortIndex: "999999",
        content: .item(.user(UserIdentity(userID: userID))))
    ]

    var posts: [PostPatch] = []
    for idx in 0..<postCount {
      let postID = PostIdentity(postID: "prof-post-\(idx)")
      var patch = PostPatch(id: postID)
      patch.author = .value(UserIdentity(userID: userID))
      let body =
        "Profile post #\(idx) with enough copy to take realistic vertical space in the feed."
      patch.content = .value(
        .plain(TextDocument(rawText: body, textRevision: "p-\(idx)", indexUnit: .utf16)))
      patch.counts[.likes] = .value(likesByIndex[idx] ?? (idx + 1))
      if mediaIndices.contains(idx) {
        let media = Media(
          id: .remote("m-\(idx)"),
          kind: .image,
          previewURL: URL(string: "https://example.invalid/m-\(idx).jpg"),
          alt: "Photo \(idx)",
          width: 800,
          height: 800,
          durationMilliseconds: nil,
          variants: [])
        patch.media = .value([media])
      }
      if sensitiveIndices.contains(idx) {
        patch.mediaWarning = .value(
          PostMediaWarning(title: "Sensitive content", text: "Sensitive media"))
      }
      posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "prof-entry-\(idx)"),
          sortIndex: String(5000 - idx),
          content: .item(.post(.present(postID), repost: nil)),
          pinned: idx == pinnedIndex))
    }
    delta.posts = posts
    return (entries, delta)
  }

  private func makeCommunityEntries(
    query: QueryIdentity,
    communityID: String,
    name: String,
    description: String,
    postCount: Int,
    keywordIndices: Set<Int> = []
  ) -> ([TimelineEntry], EntityDelta) {
    var delta = EntityDelta()
    let summary = CommunitySummary(
      id: communityID,
      name: name,
      memberCount: 420,
      role: "Member",
      description: description,
      rules: [
        CommunityRule(name: "Stay on topic", description: "Keep posts focused."),
        CommunityRule(name: "Be constructive", description: "Respect fellow readers."),
        CommunityRule(name: "Share sources", description: "Link primary material."),
      ],
      joinPolicy: "Open")

    var entries: [TimelineEntry] = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "community-header-\(communityID)"),
        sortIndex: "999999",
        content: .item(.community(summary)))
    ]
    var posts: [PostPatch] = []
    for idx in 0..<postCount {
      let postID = PostIdentity(postID: "comm-post-\(idx)")
      var patch = PostPatch(id: postID)
      let keyword = keywordIndices.contains(idx) ? " swift-needle" : ""
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: "Community post \(idx)\(keyword) with enough text to scroll past the header.",
            textRevision: "c-\(idx)", indexUnit: .utf16)))
      posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "comm-entry-\(idx)"),
          sortIndex: String(5000 - idx),
          content: .item(.post(.present(postID), repost: nil))))
    }
    delta.posts = posts
    return (entries, delta)
  }

  // MARK: - 1. Sticky Section Controls: Single Instance, No First-Row Overlap, Chrome Tracking

  @Test(.timeLimit(.minutes(1)))
  func stickySectionControlsPinBelowNavBarAsSingleInstanceAndTrackChromeChanges() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(account: owner.id, timeline: .user, owner: "user-1")
    let (entries, delta) = makeProfileEntries(
      query: query, userID: "user-1", name: "Ada Lovelace",
      bio: String(repeating: "Analytical Engine pioneer. ", count: 6), postCount: 20)
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: HeaderScriptedSource { makeDelivery(ticket: $0, entries: entries, delta: delta) })
    let model = TimelinePageModel()
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)

    let state = HeaderStickySectionState()

    struct StickyHarness: View {
      let query: QueryIdentity
      let owner: AccountRef
      let reader: TimelineReader
      let mediaEnv: MediaEnvironment
      let model: TimelinePageModel
      let preferences: PreferencesModel
      let state: HeaderStickySectionState

      var body: some View {
        NavigationStack {
          TimelinePageView(
            query: query, account: owner, reader: reader, images: HeaderTestImages(),
            environment: mediaEnv, model: model
          )
          .sectionControls(id: state.tab) {
            Picker(
              "Profile section", selection: Binding(get: { state.tab }, set: { state.tab = $0 })
            ) {
              Text("Posts").tag(0)
              Text("Replies").tag(1)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("profile-sections")
          }
          .navigationTitle("Profile")
          .navigationBarTitleDisplayMode(.inline)
          .toolbar(state.barsHidden ? .hidden : .visible, for: .navigationBar)
        }
        .transformEnvironment(\.readingServices) { $0.preferences = preferences }
        .environment(\.networkPath, state.network)
        .environment(\.scenePhase, .active)
        .environment(\.timelinePageVisible, true)
      }
    }

    let host = UIHostingController(
      rootView: StickyHarness(
        query: query, owner: owner, reader: reader, mediaEnv: mediaEnv,
        model: model, preferences: preferences, state: state))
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
      return model.rows.count == 21
        && self.findCollectionView(in: host.view, id: "timeline-page") != nil
    }
    let cv = try #require(findCollectionView(in: host.view, id: "timeline-page"))
    let controller = try #require(findController(for: cv))
    let navBar = try #require(findNavBar(in: host.view))

    try await waitForNativeFrame {
      cv.layoutIfNeeded()
      return cv.supplementaryView(
        forElementKind: TimelineCollectionLayout.sectionControlsElementKind,
        at: TimelineCollectionLayout.sectionControlsIndexPath) != nil
    }

    // 1. Unpinned at top: section controls sit below header; first post sits below section controls.
    let headerID = TimelineListItemID.row(
      .entry(EntryIdentity(query: query, entryID: "profile-owner-user-1")))
    let firstPostID = TimelineListItemID.row(
      .entry(EntryIdentity(query: query, entryID: "prof-entry-0")))
    let headerFrame = try #require(controller.layout.frame(for: headerID))
    let firstPostFrame = try #require(controller.layout.frame(for: firstPostID))
    let stickyUnpinned = try #require(controller.layout.stickyDisplayFrame())
    #expect(!controller.layout.isStickyPinned())
    #expect(abs(stickyUnpinned.minY - headerFrame.maxY) <= 1.0)
    #expect(firstPostFrame.minY >= stickyUnpinned.maxY - 0.5)

    // Exactly ONE supplementary view & ONE segmented control in the entire window hierarchy.
    let suppViewsUnpinned = findAllViews(in: window) { $0 is TimelineHostedSupplementaryView }
    let segControlsUnpinned = findAllViews(in: window) { $0 is UISegmentedControl }
    #expect(suppViewsUnpinned.count == 1)
    #expect(segControlsUnpinned.count == 1)

    // 2. Scroll right to naturalY + 120: controls pin directly underneath navigation bar; still only ONE copy.
    let pinnedVisibleTop = headerFrame.maxY + 120
    cv.setContentOffset(
      CGPoint(x: 0, y: pinnedVisibleTop - cv.adjustedContentInset.top), animated: false)
    cv.layoutIfNeeded()
    controller.scrollViewDidScroll(cv)
    try await nextNativeFrame()

    #expect(controller.layout.isStickyPinned())
    #expect(controller.currentInput?.surface.sectionControlsPinned == true)

    let suppView = try #require(
      cv.supplementaryView(
        forElementKind: TimelineCollectionLayout.sectionControlsElementKind,
        at: TimelineCollectionLayout.sectionControlsIndexPath)
        as? TimelineHostedSupplementaryView)
    let navMaxY = navBar.convert(navBar.bounds, to: window).maxY
    let suppScreenFrame = suppView.convert(suppView.bounds, to: window)
    #expect(
      abs(suppScreenFrame.minY - navMaxY) <= 1.5,
      "Pinned controls minY (\(suppScreenFrame.minY)) should sit below nav bar (\(navMaxY))")

    let suppViewsPinned = findAllViews(in: window) { $0 is TimelineHostedSupplementaryView }
    let segControlsPinned = findAllViews(in: window) { $0 is UISegmentedControl }
    #expect(suppViewsPinned.count == 1)
    #expect(segControlsPinned.count == 1)

    // 3. When scrolled to the exact pin threshold (naturalY), the first post is completely below the pinned bar.
    cv.setContentOffset(
      CGPoint(x: 0, y: headerFrame.maxY + 1 - cv.adjustedContentInset.top), animated: false)
    cv.layoutIfNeeded()
    controller.scrollViewDidScroll(cv)
    try await nextNativeFrame()
    let pinnedFrameAtThreshold = try #require(controller.layout.stickyDisplayFrame())
    #expect(firstPostFrame.minY >= pinnedFrameAtThreshold.maxY - 1.5)

    // 4. Hiding and restoring the navigation bar moves the pinned supplementary view cleanly
    // with adjustedContentInset.top, and showing/hiding a top status bar (Offline) tracks it too.
    cv.setContentOffset(
      CGPoint(x: 0, y: headerFrame.maxY + 180 - cv.adjustedContentInset.top), animated: false)
    cv.layoutIfNeeded()
    controller.scrollViewDidScroll(cv)
    try await nextNativeFrame()

    let cvScreenTop = cv.convert(cv.bounds, to: window).minY
    let navVisibleInset = cv.adjustedContentInset.top
    state.barsHidden = true
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      cv.layoutIfNeeded()
      return cv.adjustedContentInset.top < navVisibleInset - 20
    }
    let hiddenInset = cv.adjustedContentInset.top
    let suppWhileHidden = suppView.convert(suppView.bounds, to: window)
    #expect(
      abs(suppWhileHidden.minY - (cvScreenTop + hiddenInset)) <= 1.5,
      "Pinned bar failed to track hidden nav bar: \(suppWhileHidden.minY) vs \(cvScreenTop + hiddenInset)"
    )

    state.barsHidden = false
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      cv.layoutIfNeeded()
      return abs(cv.adjustedContentInset.top - navVisibleInset) <= 1.5
    }
    let suppAfterRestore = suppView.convert(suppView.bounds, to: window)
    #expect(
      abs(suppAfterRestore.minY - (cvScreenTop + cv.adjustedContentInset.top)) <= 1.5,
      "Pinned bar failed to track restored nav bar: \(suppAfterRestore.minY) vs \(cvScreenTop + cv.adjustedContentInset.top)"
    )

    // Offline status bar appears above the list -> additionalSafeAreaInsets.top grows -> pinned bar follows.
    state.network = NetworkPathState(generation: 2, isSatisfied: false)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      cv.layoutIfNeeded()
      return cv.adjustedContentInset.top > navVisibleInset + 16
    }
    let suppWithOfflineBar = suppView.convert(suppView.bounds, to: window)
    #expect(
      abs(suppWithOfflineBar.minY - (cvScreenTop + cv.adjustedContentInset.top)) <= 1.5,
      "Pinned bar failed to track offline status bar: \(suppWithOfflineBar.minY) vs \(cvScreenTop + cv.adjustedContentInset.top)"
    )

    state.network = NetworkPathState(generation: 3, isSatisfied: true)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      cv.layoutIfNeeded()
      return abs(cv.adjustedContentInset.top - navVisibleInset) <= 1.5
    }
    let suppBackOnline = suppView.convert(suppView.bounds, to: window)
    #expect(abs(suppBackOnline.minY - (cvScreenTop + cv.adjustedContentInset.top)) <= 1.5)
  }

  // MARK: - 2. Header Height Growth: Exact Delta Below Header at Top, Stationary Below Header When Scrolled

  @Test(.timeLimit(.minutes(1)))
  func headerHeightGrowthMovesRowsByExactDeltaAtTopAndStaysStationaryPastHeader() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(account: owner.id, timeline: .communityMedia, owner: "comm-1")
    var delta = EntityDelta()
    var entries: [TimelineEntry] = []
    var posts: [PostPatch] = []
    for idx in 0..<20 {
      let id = PostIdentity(postID: "grow-post-\(idx)")
      var patch = PostPatch(id: id)
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: "Body row \(idx) under dynamic header.", textRevision: "g-\(idx)",
            indexUnit: .utf16)))
      posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "grow-entry-\(idx)"),
          sortIndex: String(5000 - idx),
          content: .item(.post(.present(id), repost: nil))))
    }
    delta.posts = posts

    let fixedEntries = entries
    let fixedDelta = delta
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: HeaderScriptedSource {
        makeDelivery(ticket: $0, entries: fixedEntries, delta: fixedDelta)
      })
    let model = TimelinePageModel()

    let headerState = HeaderDynamicHeightState()

    struct DynamicHeaderHarness: View {
      let query: QueryIdentity
      let owner: AccountRef
      let reader: TimelineReader
      let mediaEnv: MediaEnvironment
      let model: TimelinePageModel
      let state: HeaderDynamicHeightState

      var body: some View {
        NavigationStack {
          TimelinePageView(
            query: query, account: owner, reader: reader, images: HeaderTestImages(),
            environment: mediaEnv, model: model
          )
          .ownerHeader(id: state.revision) {
            VStack(alignment: .leading, spacing: 8) {
              Text("Dynamic Header Title").font(.headline)
              Text("Base description line.").font(.body)
              if state.extraHeight > 0 {
                ForEach(0..<6, id: \.self) { line in
                  Text("Expanded header retry or bio detail line \(line).")
                }
              }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
          }
          .sectionControls(id: 1) {
            Picker("Section", selection: .constant(0)) {
              Text("Latest").tag(0)
              Text("Media").tag(1)
            }.pickerStyle(.segmented)
          }
          .navigationTitle("Community")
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
      rootView: DynamicHeaderHarness(
        query: query, owner: owner, reader: reader, mediaEnv: mediaEnv,
        model: model, state: headerState))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    let firstRowID = TimelineListItemID.row(
      .entry(EntryIdentity(query: query, entryID: "grow-entry-0")))
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.rows.count == 20
        && self.findCollectionView(in: host.view, id: "timeline-page") != nil
    }
    let cv = try #require(findCollectionView(in: host.view, id: "timeline-page"))
    let controller = try #require(findController(for: cv))
    for _ in 0..<3 { try await nextNativeFrame() }

    // 1. At top: grow header by +90 pt -> row 0 moves down by exactly headerDelta.
    let headerBefore = try #require(controller.layout.frame(for: .ownerHeader))
    let row0Before = try #require(controller.layout.frame(for: firstRowID))
    let offsetBefore = cv.contentOffset.y

    headerState.extraHeight = 90
    headerState.revision += 1
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      cv.layoutIfNeeded()
      return (controller.layout.frame(for: .ownerHeader)?.height ?? 0) > headerBefore.height + 60
    }
    let headerAfter = try #require(controller.layout.frame(for: .ownerHeader))
    let row0After = try #require(controller.layout.frame(for: firstRowID))
    let headerDelta = headerAfter.height - headerBefore.height
    let rowDelta = row0After.minY - row0Before.minY
    #expect(abs(rowDelta - headerDelta) <= 1.0)
    #expect(abs(cv.contentOffset.y - offsetBefore) <= 1.0)

    // 2. Scrolled well below the header: when header grows above the viewport, visible row stays put.
    let targetVisibleTop = headerAfter.maxY + 320
    cv.setContentOffset(
      CGPoint(x: 0, y: targetVisibleTop - cv.adjustedContentInset.top), animated: false)
    cv.layoutIfNeeded()
    controller.scrollViewDidScroll(cv)
    for _ in 0..<2 { try await nextNativeFrame() }

    let visibleAnchor = try #require(controller.captureCurrentVisualAnchor())
    let anchorFrameBefore = try #require(controller.layout.frame(for: visibleAnchor.itemID))
    let anchorScreenYBefore = anchorFrameBefore.minY - cv.contentOffset.y

    // Simulate header self-sizing while scrolled below it via layout invalidation context.
    let headerIndexPath = IndexPath(item: 0, section: 0)
    let origAttrs = try #require(controller.layout.layoutAttributesForItem(at: headerIndexPath))
    let prefAttrs = try #require(origAttrs.copy() as? UICollectionViewLayoutAttributes)
    prefAttrs.size.height = origAttrs.size.height + 70
    let ctx = controller.layout.invalidationContext(
      forPreferredLayoutAttributes: prefAttrs, withOriginalAttributes: origAttrs)
    #expect(abs(ctx.contentOffsetAdjustment.y - 70) <= 0.5)
    controller.layout.invalidateLayout(with: ctx)
    cv.layoutIfNeeded()

    let anchorFrameAfter = try #require(controller.layout.frame(for: visibleAnchor.itemID))
    let anchorScreenYAfter = anchorFrameAfter.minY - cv.contentOffset.y
    #expect(
      abs(anchorScreenYAfter - anchorScreenYBefore) <= 1.0,
      "Visible row shifted when header grew above viewport: before=\(anchorScreenYBefore) after=\(anchorScreenYAfter)"
    )
  }

  // MARK: - 3. Entity Navigation Title Driven by Header Visibility

  @Test(.timeLimit(.minutes(1)))
  func entityNavigationTitleFollowsActualHeaderVisibilityInsteadOfFixed180Pt() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(account: owner.id, timeline: .user, owner: "user-entity")
    let tallBio = String(
      repeating: "Long biography line to push header past 260 points.\n", count: 8)
    let (entries, delta) = makeProfileEntries(
      query: query, userID: "user-entity", name: "Grace Hopper", bio: tallBio, postCount: 20)
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: HeaderScriptedSource { makeDelivery(ticket: $0, entries: entries, delta: delta) })
    let model = TimelinePageModel()

    let probe = HeaderEntityTitleProbe()

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
    let host = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: query, account: owner, reader: reader, images: HeaderTestImages(),
          environment: mediaEnv, model: model
        )
        .onPreferenceChange(EntityNavigationTitleKey.self) { probe.observed = $0 }
        .entityNavigationTitle("Profile")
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

    let headerID = TimelineListItemID.row(
      .entry(EntryIdentity(query: query, entryID: "profile-owner-user-entity")))
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.rows.count == 21
        && self.findCollectionView(in: host.view, id: "timeline-page") != nil
    }
    let cv = try #require(findCollectionView(in: host.view, id: "timeline-page"))
    let controller = try #require(findController(for: cv))
    for _ in 0..<3 { try await nextNativeFrame() }

    let headerFrame = try #require(controller.layout.frame(for: headerID))
    #expect(headerFrame.height > 220, "Test fixture header must exceed legacy 180pt threshold")
    #expect(probe.observed == nil)

    // Scroll to 190 pt (past old 180 pt threshold, but header is still visible): title stays fallback.
    cv.setContentOffset(CGPoint(x: 0, y: 190 - cv.adjustedContentInset.top), animated: false)
    cv.layoutIfNeeded()
    controller.scrollViewDidScroll(cv)
    try await nextNativeFrame()
    #expect(probe.observed == nil)

    // Scroll past actual header bottom: entity title switches to "Grace Hopper".
    cv.setContentOffset(
      CGPoint(x: 0, y: headerFrame.maxY + 24 - cv.adjustedContentInset.top), animated: false)
    cv.layoutIfNeeded()
    controller.scrollViewDidScroll(cv)
    try await waitForNativeFrame { probe.observed == "Grace Hopper" }
    #expect(probe.observed == "Grace Hopper")

    // Scroll back so header re-enters view: entity title reverts to nil (fallback "Profile").
    cv.setContentOffset(
      CGPoint(x: 0, y: max(0, headerFrame.maxY - 60) - cv.adjustedContentInset.top),
      animated: false)
    cv.layoutIfNeeded()
    controller.scrollViewDidScroll(cv)
    try await waitForNativeFrame { probe.observed == nil }
    #expect(probe.observed == nil)
  }

  // MARK: - 4. Media 3-Column Grid: Reading-Width Constrained, Alternating Full-Width, Accessibility Fallback & Restore

  @Test(.timeLimit(.minutes(1)))
  func mediaGridLaysOutAlternatingSectionsRespectsWidthAndAccessibilityAndRestoresPosition()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(
      account: owner.id, timeline: .user, owner: "user-media", child: "media", filter: "photos")
    // 18 media posts: index 5 is marked sensitive so it occupies a full-width row between grid runs.
    let (entries, delta) = makeProfileEntries(
      query: query, userID: "user-media", name: "Media Author", bio: "Photos",
      postCount: 18, mediaIndices: Set(0..<18), sensitiveIndices: [5])
    // Media feed rows do not include the user header row (borrowed header instead).
    let mediaEntries = Array(entries.dropFirst())
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: HeaderScriptedSource { makeDelivery(ticket: $0, entries: mediaEntries, delta: delta) }
    )

    let state = HeaderMediaGridState()
    let model = TimelinePageModel()

    struct MediaGridHarness: View {
      let query: QueryIdentity
      let owner: AccountRef
      let reader: TimelineReader
      let mediaEnv: MediaEnvironment
      let model: TimelinePageModel
      let state: HeaderMediaGridState

      var body: some View {
        NavigationStack {
          TimelinePageView(
            query: query, account: owner, reader: reader, images: HeaderTestImages(),
            environment: mediaEnv, model: model
          )
          .ownerHeader(id: "media-hdr") {
            Text("Media Author").font(.headline).frame(height: 80)
          }
          .profileMediaGrid(true)
          .navigationTitle("Profile")
          .navigationBarTitleDisplayMode(.inline)
        }
        .environment(\.dynamicTypeSize, state.dynamicType)
        .environment(\.scenePhase, .active)
        .environment(\.timelinePageVisible, true)
      }
    }

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    // Wide 820 pt container to verify centering within ReadingStyle.readingWidth (680 pt).
    window.frame = CGRect(x: 0, y: 0, width: 820, height: 900)
    let host = UIHostingController(
      rootView: MediaGridHarness(
        query: query, owner: owner, reader: reader, mediaEnv: mediaEnv,
        model: model, state: state))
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
      return model.rows.count == 18
        && self.findCollectionView(in: host.view, id: "timeline-page") != nil
    }
    let cv = try #require(findCollectionView(in: host.view, id: "timeline-page"))
    let controller = try #require(findController(for: cv))
    for _ in 0..<3 { try await nextNativeFrame() }

    func id(_ index: Int) -> TimelineListItemID {
      .row(.entry(EntryIdentity(query: query, entryID: "prof-entry-\(index)")))
    }

    let f0 = try #require(controller.layout.frame(for: id(0)))
    let f1 = try #require(controller.layout.frame(for: id(1)))
    let f2 = try #require(controller.layout.frame(for: id(2)))
    let f3 = try #require(controller.layout.frame(for: id(3)))
    let f5Masked = try #require(controller.layout.frame(for: id(5)))
    let f6 = try #require(controller.layout.frame(for: id(6)))

    let expectedTileWidth = (ReadingStyle.readingWidth - 8) / 3
    let expectedOriginX = (cv.bounds.width - ReadingStyle.readingWidth) / 2
    #expect(abs(f0.width - expectedTileWidth) <= 1.0)
    #expect(abs(f0.height - expectedTileWidth) <= 1.0)
    #expect(abs(f1.width - f0.width) <= 0.5 && abs(f2.width - f0.width) <= 0.5)
    #expect(abs(f0.minX - expectedOriginX) <= 1.0)
    #expect(abs(f1.minX - (f0.maxX + 4)) <= 0.5)
    #expect(abs(f2.minX - (f1.maxX + 4)) <= 0.5)
    #expect(abs(f3.minY - (f0.maxY + 4)) <= 0.5)
    // Sensitive masked item occupies full container width between grid runs.
    #expect(abs(f5Masked.width - cv.bounds.width) <= 1.0)
    #expect(f5Masked.minY >= f3.maxY - 0.5)
    // Next grid run starts cleanly right below the masked full-width row.
    #expect(abs(f6.minY - f5Masked.maxY) <= 1.0)
    #expect(abs(f6.width - expectedTileWidth) <= 1.0)

    // Scroll down into the second grid run and save position.
    let targetOffset = f6.minY - cv.adjustedContentInset.top
    cv.setContentOffset(CGPoint(x: 0, y: targetOffset), animated: false)
    cv.layoutIfNeeded()
    controller.scrollViewDidScroll(cv)
    try await nextNativeFrame()
    let savedNormalized = cv.contentOffset.y + cv.adjustedContentInset.top

    // Accessibility Dynamic Type disables grid so all rows span full width.
    state.dynamicType = .accessibility3
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      cv.layoutIfNeeded()
      return abs((controller.layout.frame(for: id(0))?.width ?? 0) - cv.bounds.width) <= 1.0
    }
    #expect(abs((controller.layout.frame(for: id(1))?.width ?? 0) - cv.bounds.width) <= 1.0)

    // Returning to regular size re-enables grid and keeps reading near the saved item.
    state.dynamicType = .large
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      cv.layoutIfNeeded()
      return abs((controller.layout.frame(for: id(0))?.width ?? 0) - expectedTileWidth) <= 1.0
    }
    let currentAnchor = try #require(model.currentViewport)
    #expect(currentAnchor.entryID != "prof-entry-0")
    await model.saveViewport()?.value
    model.stop()

    // Reopening from cache restores the saved scroll position in the media grid.
    let reopenedModel = TimelinePageModel()
    let reopenedHost = UIHostingController(
      rootView: MediaGridHarness(
        query: query, owner: owner, reader: reader, mediaEnv: mediaEnv,
        model: reopenedModel, state: state))
    window.rootViewController = reopenedHost
    defer { reopenedModel.stop() }
    try await waitForNativeFrame {
      reopenedHost.view.layoutIfNeeded()
      guard reopenedModel.rows.count == 18,
        let reopenedCV = self.findCollectionView(in: reopenedHost.view, id: "timeline-page")
      else { return false }
      return (reopenedCV.contentOffset.y + reopenedCV.adjustedContentInset.top) > 150
    }
    let reopenedCV = try #require(findCollectionView(in: reopenedHost.view, id: "timeline-page"))
    let reopenedNormalized = reopenedCV.contentOffset.y + reopenedCV.adjustedContentInset.top
    #expect(savedNormalized > 200)
    #expect(reopenedNormalized > 150)
  }

  // MARK: - 5. Profile Latest / Popular Sort Switch in Same Controller

  @Test(.timeLimit(.minutes(1)))
  func profilePopularSortSwitchesSnapshotInSameControllerAndRestoresLatestPosition() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(account: owner.id, timeline: .user, owner: "user-sort")
    let (entries, delta) = makeProfileEntries(
      query: query, userID: "user-sort", name: "Sort Author", bio: "Posts",
      postCount: 20, pinnedIndex: 2, likesByIndex: [14: 999, 7: 500])
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: HeaderScriptedSource { makeDelivery(ticket: $0, entries: entries, delta: delta) })
    let model = TimelinePageModel()

    let state = HeaderProfileSortState()

    struct SortHarness: View {
      let query: QueryIdentity
      let owner: AccountRef
      let reader: TimelineReader
      let mediaEnv: MediaEnvironment
      let model: TimelinePageModel
      let state: HeaderProfileSortState

      var body: some View {
        NavigationStack {
          TimelinePageView(
            query: query, account: owner, reader: reader, images: HeaderTestImages(),
            environment: mediaEnv, model: model
          )
          .profilePostSort(state.sort)
          .navigationTitle("Profile")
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
      rootView: SortHarness(
        query: query, owner: owner, reader: reader, mediaEnv: mediaEnv, model: model, state: state))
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
      return model.rows.count == 21
        && self.findCollectionView(in: host.view, id: "timeline-page") != nil
    }
    let cv = try #require(findCollectionView(in: host.view, id: "timeline-page"))
    let controller = try #require(findController(for: cv))
    let controllerID = ObjectIdentifier(controller)
    for _ in 0..<2 { try await nextNativeFrame() }

    // Scroll mid-feed in Latest mode.
    cv.setContentOffset(CGPoint(x: 0, y: 520 - cv.adjustedContentInset.top), animated: false)
    cv.layoutIfNeeded()
    controller.scrollViewDidScroll(cv)
    try await nextNativeFrame()
    let latestSavedNormalized = cv.contentOffset.y + cv.adjustedContentInset.top
    let latestOrder = controller.appliedItems

    // Switch to Popular: same controller, header -> pinned (#2) -> top-liked (#14) -> #7.
    state.sort = .popular
    let post14ID = TimelineListItemID.row(
      .entry(EntryIdentity(query: query, entryID: "prof-entry-14")))
    let post2ID = TimelineListItemID.row(
      .entry(EntryIdentity(query: query, entryID: "prof-entry-2")))
    let post7ID = TimelineListItemID.row(
      .entry(EntryIdentity(query: query, entryID: "prof-entry-7")))
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return controller.appliedItems.count == 21 && controller.appliedItems[1] == post2ID
        && controller.appliedItems[2] == post14ID && controller.appliedItems[3] == post7ID
    }
    let cvDuringPopular = try #require(findCollectionView(in: host.view, id: "timeline-page"))
    let controllerDuringPopular = try #require(findController(for: cvDuringPopular))
    #expect(ObjectIdentifier(controllerDuringPopular) == controllerID)

    // Switch back to Latest: same controller, original order & scroll position restored.
    state.sort = .latest
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return controller.appliedItems == latestOrder
    }
    for _ in 0..<2 { try await nextNativeFrame() }
    let restoredNormalized = cv.contentOffset.y + cv.adjustedContentInset.top
    #expect(ObjectIdentifier(controller) == controllerID)
    #expect(
      abs(restoredNormalized - latestSavedNormalized) <= 1.5,
      "Latest position drifted after Popular round-trip: expected=\(latestSavedNormalized) got=\(restoredNormalized)"
    )
  }

  // MARK: - 6. Community Local Search: Header + Search Bar Retained & Position Restored on Clear

  @Test(.timeLimit(.minutes(1)))
  func communityLocalSearchRetainsHeaderAndSearchBarAndRestoresPositionOnClear() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(account: owner.id, timeline: .community, owner: "comm-search")
    let (entries, delta) = makeCommunityEntries(
      query: query, communityID: "comm-search", name: "Swift Readers",
      description: "A community for Swift engineering.", postCount: 20, keywordIndices: [2, 9, 15])
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: HeaderScriptedSource { makeDelivery(ticket: $0, entries: entries, delta: delta) })
    let model = TimelinePageModel()

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
    let host = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: query, account: owner, reader: reader, images: HeaderTestImages(),
          environment: mediaEnv, model: model, showsLoadedSearch: true
        )
        .sectionControls(id: "latest") {
          Picker("Sort", selection: .constant("latest")) {
            Text("Latest").tag("latest")
            Text("Top").tag("top")
          }.pickerStyle(.segmented)
        }
        .navigationTitle("Community")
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
      return model.localSearchRows.count == 21
        && self.findCollectionView(in: host.view, id: "timeline-page") != nil
    }
    let cv = try #require(findCollectionView(in: host.view, id: "timeline-page"))
    let controller = try #require(findController(for: cv))
    let controllerID = ObjectIdentifier(controller)
    for _ in 0..<2 { try await nextNativeFrame() }

    #expect(controller.appliedItems.contains(.communityLocalSearchControls))
    #expect(controller.layout.hasStickySectionControls)

    // Scroll mid-feed before searching.
    cv.setContentOffset(CGPoint(x: 0, y: 500 - cv.adjustedContentInset.top), animated: false)
    cv.layoutIfNeeded()
    controller.scrollViewDidScroll(cv)
    try await nextNativeFrame()
    let savedNormalized = cv.contentOffset.y + cv.adjustedContentInset.top

    // Enter local search: same controller, keeps community header + search bar + match count.
    model.searchLoadedPosts("swift-needle")
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return model.isSearchingLoadedPosts
        && model.matchingLocalPostCount == 3
        && cv.accessibilityIdentifier == "community-search-results"
        && controller.appliedItems.contains(.localSearchCommunityHeader)
    }
    #expect(ObjectIdentifier(controller) == controllerID)
    #expect(!controller.layout.hasStickySectionControls)
    #expect(
      controller.appliedItems.prefix(3) == [
        .localSearchCommunityHeader, .communityLocalSearchControls, .localSearchHeader,
      ])
    #expect(model.matchingLocalPostCount == 3)

    // Clear search: same controller, restores original list and exact scroll position.
    model.searchLoadedPosts("")
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return !model.isSearchingLoadedPosts && cv.accessibilityIdentifier == "timeline-page"
    }
    for _ in 0..<2 { try await nextNativeFrame() }
    let restoredNormalized = cv.contentOffset.y + cv.adjustedContentInset.top
    #expect(ObjectIdentifier(controller) == controllerID)
    #expect(controller.layout.hasStickySectionControls)
    #expect(
      abs(restoredNormalized - savedNormalized) <= 1.5,
      "Community position drifted after clearing local search: expected=\(savedNormalized) got=\(restoredNormalized)"
    )
  }

  // MARK: - 7. Multi-Segment Accessibility Tree Exposes Only Active Segment

  @Test(.timeLimit(.minutes(1)))
  func multiSegmentZStackExposesOnlyActiveTimelinePageInAccessibilityTree() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: HeaderScriptedSource { ticket in
        let query = ticket.binding.query
        let key = query.child ?? "posts"
        var delta = EntityDelta()
        var entries: [TimelineEntry] = []
        var posts: [PostPatch] = []
        for idx in 0..<16 {
          let id = PostIdentity(postID: "\(key)-p-\(idx)")
          var patch = PostPatch(id: id)
          patch.content = .value(
            .plain(
              TextDocument(
                rawText: "Segment \(key) post \(idx)", textRevision: "\(key)-\(idx)",
                indexUnit: .utf16)))
          posts.append(patch)
          entries.append(
            TimelineEntry(
              id: EntryIdentity(query: query, entryID: "\(key)-e-\(idx)"),
              sortIndex: String(500 - idx),
              content: .item(.post(.present(id), repost: nil))))
        }
        delta.posts = posts
        return makeDelivery(ticket: ticket, entries: entries, delta: delta)
      })

    let state = HeaderMultiSegmentState()
    let postsModel = TimelinePageModel()
    let repliesModel = TimelinePageModel()

    struct MultiSegHarness: View {
      let owner: AccountRef
      let reader: TimelineReader
      let mediaEnv: MediaEnvironment
      let postsModel: TimelinePageModel
      let repliesModel: TimelinePageModel
      let state: HeaderMultiSegmentState

      var body: some View {
        NavigationStack {
          ZStack {
            ForEach(Array(state.visited).sorted { $0.rawValue < $1.rawValue }, id: \.self) { feed in
              TimelinePageView(
                query: QueryIdentity(
                  account: owner.id, timeline: .user, owner: "seg-user", child: feed.queryChild),
                account: owner, reader: reader, images: HeaderTestImages(), environment: mediaEnv,
                model: feed == .posts ? postsModel : repliesModel
              )
              .ownsNavigationChrome(false)
              .environment(\.timelinePageVisible, state.selected == feed)
              .opacity(state.selected == feed ? 1 : 0)
              .allowsHitTesting(state.selected == feed)
              .accessibilityHidden(state.selected != feed)
            }
          }
          .navigationTitle("Profile")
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
      rootView: MultiSegHarness(
        owner: owner, reader: reader, mediaEnv: mediaEnv,
        postsModel: postsModel, repliesModel: repliesModel, state: state))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      postsModel.stop()
      repliesModel.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return postsModel.rows.count == 16
    }
    let initialAccessible = findAccessibleTimelineCollectionViews(in: window)
    #expect(initialAccessible.count == 1)
    let postsCV = try #require(initialAccessible.first)
    let postsController = try #require(findController(for: postsCV))
    postsCV.setContentOffset(CGPoint(x: 0, y: 180), animated: false)
    postsCV.layoutIfNeeded()
    postsController.scrollViewDidScroll(postsCV)
    let savedPostsNormalized = postsCV.contentOffset.y + postsCV.adjustedContentInset.top

    // Switch to Replies: hidden segment detaches its collection view so ONLY Replies exists in
    // the view & accessibility hierarchy.
    state.visited.insert(.replies)
    state.selected = .replies
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return repliesModel.rows.count == 16 && postsCV.superview == nil
    }
    let allMounted = findAllCollectionViews(in: window)
    #expect(allMounted.count == 1)
    let repliesAccessible = findAccessibleTimelineCollectionViews(in: window)
    #expect(repliesAccessible.count == 1)
    let repliesCV = try #require(repliesAccessible.first)
    let repliesController = try #require(findController(for: repliesCV))
    #expect(repliesCV !== postsCV)
    #expect(postsCV.superview == nil)
    #expect(postsCV.accessibilityIdentifier == nil)
    #expect(postsCV.accessibilityElementsHidden == true)
    #expect(postsController.view.isHidden == true)
    let postsCells = postsCV.visibleCells.compactMap { $0 as? TimelineHostedCollectionCell }
    #expect(postsCells.allSatisfy { $0.hostedVisibility?.isDisplayed == false })

    // Switch back to Posts: ONLY Posts is mounted & accessible, and its scroll position returns.
    state.selected = .posts
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return postsCV.superview != nil && repliesCV.superview == nil
    }
    let backMounted = findAllCollectionViews(in: window)
    #expect(backMounted.count == 1)
    let backAccessible = findAccessibleTimelineCollectionViews(in: window)
    #expect(backAccessible.count == 1)
    #expect(backAccessible.first === postsCV)
    #expect(repliesCV.superview == nil)
    #expect(repliesCV.accessibilityIdentifier == nil)
    #expect(repliesController.view.isHidden == true)
    let restoredPostsNormalized = postsCV.contentOffset.y + postsCV.adjustedContentInset.top
    #expect(abs(restoredPostsNormalized - savedPostsNormalized) <= 2.0)
  }

  // MARK: - 8. ListDirectoryPage Hidden Segment Subtitle Isolation & List/Profile Empty States

  @Test(.timeLimit(.minutes(1)))
  func listDirectoryHiddenSegmentDoesNotOverwriteSubtitleAndEmptyStatesRender() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let yoursQuery = QueryIdentity(account: owner.id, timeline: .lists)
    let membershipsQuery = QueryIdentity(
      account: owner.id, timeline: .userLists, owner: owner.id.userID,
      child: UserListDirectory.memberships.rawValue)

    // Pre-populate cache for the hidden memberships segment so reopening offline yields `.stale`.
    let cachedList = ListSummary(id: "cached-list-1", name: "Cached Membership List")
    let staleEntry = TimelineEntry(
      id: EntryIdentity(query: membershipsQuery, entryID: "list-cached-1"),
      sortIndex: "100",
      content: .item(.list(cachedList)))
    do {
      let seedCache = try TimelineFileCache(root: root)
      let seedReader = TimelineReader(
        store: TimelineStore(), cache: seedCache,
        source: HeaderScriptedSource {
          makeDelivery(ticket: $0, entries: [staleEntry], delta: EntityDelta())
        })
      let binding = try await seedReader.open(
        slotID: UUID(), query: membershipsQuery, account: owner)
      _ = try await seedReader.loadWithCacheResult(.refresh, binding: binding)
      await seedReader.close(binding)
      await seedCache.close()
    }

    let source = HeaderScriptedSource { ticket in
      if ticket.binding.query.timeline == .userLists {
        throw URLError(.notConnectedToInternet)
      }
      let list = ListSummary(id: "own-list-1", name: "Fresh Own List")
      let entry = TimelineEntry(
        id: EntryIdentity(query: ticket.binding.query, entryID: "list-own-1"),
        sortIndex: "100",
        content: .item(.list(list)))
      return makeDelivery(ticket: ticket, entries: [entry], delta: EntityDelta())
    }
    let stalePolicy = TimelineCachePolicy(
      readFreshness: 0, retention: 3600, cleanupInterval: 3600,
      byteCapacity: 10_000_000, maximumEntryBytes: 1_000_000, memoryEntries: 16)
    let reader = TimelineReader(
      store: store, cache: try TimelineFileCache(root: root, policy: stalePolicy), source: source)
    let yoursModel = TimelinePageModel()
    let membershipsModel = TimelinePageModel()

    let state = HeaderListDirectoryState()

    struct DirectoryHarness: View {
      let owner: AccountRef
      let reader: TimelineReader
      let mediaEnv: MediaEnvironment
      let yoursQuery: QueryIdentity
      let membershipsQuery: QueryIdentity
      let yoursModel: TimelinePageModel
      let membershipsModel: TimelinePageModel
      let state: HeaderListDirectoryState

      var body: some View {
        NavigationStack {
          ZStack {
            TimelinePageView(
              query: yoursQuery, account: owner, reader: reader, images: HeaderTestImages(),
              environment: mediaEnv, model: yoursModel
            )
            .ownsNavigationChrome(false)
            .environment(\.timelinePageVisible, !state.showingMemberships)
            .opacity(state.showingMemberships ? 0 : 1)
            .allowsHitTesting(!state.showingMemberships)
            .accessibilityHidden(state.showingMemberships)

            if state.visitedMemberships {
              TimelinePageView(
                query: membershipsQuery, account: owner, reader: reader,
                images: HeaderTestImages(), environment: mediaEnv, model: membershipsModel
              )
              .ownsNavigationChrome(false)
              .environment(\.timelinePageVisible, state.showingMemberships)
              .opacity(state.showingMemberships ? 1 : 0)
              .allowsHitTesting(state.showingMemberships)
              .accessibilityHidden(!state.showingMemberships)
            }
          }
          .onPreferenceChange(TimelineNavigationSubtitleKey.self) {
            state.observedSavedSubtitle = $0
          }
          .stackedTimelineNavigation(
            query: state.showingMemberships ? membershipsQuery : yoursQuery, account: owner
          )
          .navigationTitle("Lists")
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
      rootView: DirectoryHarness(
        owner: owner, reader: reader, mediaEnv: mediaEnv,
        yoursQuery: yoursQuery, membershipsQuery: membershipsQuery,
        yoursModel: yoursModel, membershipsModel: membershipsModel, state: state))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      yoursModel.stop()
      membershipsModel.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    // 1. Fresh "Your lists" starts with no cached subtitle.
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return yoursModel.rows.count == 1 && yoursModel.cacheState == .fresh
    }
    #expect(state.observedSavedSubtitle == false)

    // 2. Visit stale "Lists you're on": it loads stale cache and becomes active.
    state.visitedMemberships = true
    state.showingMemberships = true
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return membershipsModel.rows.count == 1 && membershipsModel.cacheState == .stale
    }

    // 3. Switch back to fresh "Your lists": hidden stale memberships MUST NOT set subtitle true.
    state.showingMemberships = false
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return self.findAccessibleTimelineCollectionViews(in: window).count == 1
        && state.observedSavedSubtitle == false
    }
    #expect(state.observedSavedSubtitle == false)

    // 4. Verify List empty state (.addMembers) and Profile empty section render in UIKit container.
    let listQuery = QueryIdentity(account: owner.id, timeline: .list, owner: "empty-list-1")
    let listReader = TimelineReader(
      store: TimelineStore(),
      cache: try TimelineFileCache(root: root.appendingPathComponent("list")),
      source: HeaderScriptedSource { ticket in
        let list = ListSummary(
          id: "empty-list-1", name: "Zero Members List", memberCount: 0, ownerID: owner.id.userID)
        let entry = TimelineEntry(
          id: EntryIdentity(query: ticket.binding.query, entryID: "list-hdr"),
          sortIndex: "100",
          content: .item(.list(list)))
        return makeDelivery(ticket: ticket, entries: [entry], delta: EntityDelta())
      })
    let listModel = TimelinePageModel()
    let listMgmt = ListManagementModel(
      manager: EmptyListManagementService(), reader: listReader, owner: owner)
    let listHost = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: listQuery, account: owner, reader: listReader, images: HeaderTestImages(),
          environment: mediaEnv, model: listModel
        )
        .navigationTitle("List")
      }
      .transformEnvironment(\.socialActions) { $0.listManagement = listMgmt }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true))
    window.rootViewController = listHost
    defer { listModel.stop() }
    try await waitForNativeFrame {
      listHost.view.layoutIfNeeded()
      guard let cv = self.findCollectionView(in: listHost.view, id: "timeline-page"),
        let ctrl = self.findController(for: cv)
      else { return false }
      return ctrl.appliedItems.contains(.listEmptyPosts)
        && ctrl.appliedSignatures[.listEmptyPosts]
          == .listEmptyPosts(listID: "empty-list-1", empty: .addMembers)
    }

    // List empty state (.noPosts) when list has members but no returned posts.
    let noPostsListQuery = QueryIdentity(account: owner.id, timeline: .list, owner: "empty-list-2")
    let noPostsListReader = TimelineReader(
      store: TimelineStore(),
      cache: try TimelineFileCache(root: root.appendingPathComponent("list-noposts")),
      source: HeaderScriptedSource { ticket in
        let list = ListSummary(
          id: "empty-list-2", name: "Quiet List", memberCount: 4, ownerID: owner.id.userID)
        let entry = TimelineEntry(
          id: EntryIdentity(query: ticket.binding.query, entryID: "list-hdr-2"),
          sortIndex: "100",
          content: .item(.list(list)))
        return makeDelivery(ticket: ticket, entries: [entry], delta: EntityDelta())
      })
    let noPostsListModel = TimelinePageModel()
    let noPostsHost = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: noPostsListQuery, account: owner, reader: noPostsListReader,
          images: HeaderTestImages(), environment: mediaEnv, model: noPostsListModel
        )
        .navigationTitle("List")
      }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true))
    window.rootViewController = noPostsHost
    defer { noPostsListModel.stop() }
    try await waitForNativeFrame {
      noPostsHost.view.layoutIfNeeded()
      guard let cv = self.findCollectionView(in: noPostsHost.view, id: "timeline-page"),
        let ctrl = self.findController(for: cv)
      else { return false }
      return ctrl.appliedSignatures[.listEmptyPosts]
        == .listEmptyPosts(listID: "empty-list-2", empty: .noPosts)
    }

    let emptyProfileQuery = QueryIdentity(account: owner.id, timeline: .user, owner: "empty-u1")
    let (emptyProfEntries, emptyProfDelta) = makeProfileEntries(
      query: emptyProfileQuery, userID: "empty-u1", name: "Quiet User", bio: "Hi", postCount: 0)
    let emptyProfReader = TimelineReader(
      store: TimelineStore(),
      cache: try TimelineFileCache(root: root.appendingPathComponent("prof")),
      source: HeaderScriptedSource {
        makeDelivery(ticket: $0, entries: emptyProfEntries, delta: emptyProfDelta)
      })
    let emptyProfModel = TimelinePageModel()
    let profHost = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: emptyProfileQuery, account: owner, reader: emptyProfReader,
          images: HeaderTestImages(), environment: mediaEnv, model: emptyProfModel
        )
        .navigationTitle("Profile")
      }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true))
    window.rootViewController = profHost
    defer { emptyProfModel.stop() }
    try await waitForNativeFrame {
      profHost.view.layoutIfNeeded()
      guard let cv = self.findCollectionView(in: profHost.view, id: "timeline-page"),
        let ctrl = self.findController(for: cv)
      else { return false }
      return ctrl.appliedItems.contains(.profileEmptySection)
    }
  }

  // MARK: - 9. Teardown Deallocates Controller and Model

  @Test(.timeLimit(.minutes(1)))
  func headerPagesReleaseControllerAndModelOnTeardown() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(account: owner.id, timeline: .user, owner: "teardown-user")
    let (entries, delta) = makeProfileEntries(
      query: query, userID: "teardown-user", name: "Teardown User", bio: "Bio", postCount: 8)
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: HeaderScriptedSource { makeDelivery(ticket: $0, entries: entries, delta: delta) })

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)

    weak var weakController: TimelineCollectionViewController?
    weak var weakModel: TimelinePageModel?

    do {
      let model = TimelinePageModel()
      weakModel = model
      let host = UIHostingController(
        rootView: NavigationStack {
          TimelinePageView(
            query: query, account: owner, reader: reader, images: HeaderTestImages(),
            environment: mediaEnv, model: model
          )
          .sectionControls(id: 0) {
            Picker("Profile section", selection: .constant(0)) {
              Text("Posts").tag(0)
            }.pickerStyle(.segmented)
          }
          .navigationTitle("Profile")
        }
        .environment(\.scenePhase, .active)
        .environment(\.timelinePageVisible, true))
      window.rootViewController = host
      window.makeKeyAndVisible()
      try await waitForNativeFrame {
        host.view.layoutIfNeeded()
        return model.rows.count == 9
          && self.findCollectionView(in: host.view, id: "timeline-page") != nil
      }
      let cv = try #require(findCollectionView(in: host.view, id: "timeline-page"))
      weakController = findController(for: cv)
      #expect(weakController != nil)
      model.stop()
    }

    window.rootViewController = UIViewController()
    window.isHidden = true
    window.rootViewController = nil
    previousKey?.makeKey()

    try await waitForNativeFrame {
      weakController == nil && weakModel == nil
    }
    #expect(weakController == nil)
    #expect(weakModel == nil)
  }
}

private struct EmptyListManagementService: ListManaging {
  func read(_ list: String, owner: AccountRef) async throws -> ListSummary {
    throw URLError(.unsupportedURL)
  }
  func create(_ details: ListDetails, owner: AccountRef) async throws -> ListSummary {
    throw URLError(.unsupportedURL)
  }
  func resumeCreation(owner: AccountRef) async throws -> ListSummary? { nil }
  func recoverCreation(_ list: String, owner: AccountRef) async throws -> ListSummary {
    throw URLError(.unsupportedURL)
  }
  func update(_ list: String, details: ListDetails, owner: AccountRef) async throws -> ListSummary {
    throw URLError(.unsupportedURL)
  }
  func delete(_ list: String, owner: AccountRef) async throws {}
  func resumeDeletion(_ list: String, owner: AccountRef) async throws -> Bool { false }
  func setMember(_ desired: Bool, user: UserIdentity, list: String, owner: AccountRef) async throws
    -> ListSummary
  {
    throw URLError(.unsupportedURL)
  }
}
