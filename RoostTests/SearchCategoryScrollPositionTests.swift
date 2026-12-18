import CoreGraphics
import Foundation
import Observation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostPlatform
import RoostText
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

private actor SearchScrollScriptedSource: TimelineDataSource {
  private let fixtures: [QueryIdentity: ([TimelineEntry], EntityDelta)]
  private(set) var fetchCounts: [QueryIdentity: Int] = [:]

  init(_ fixtures: [QueryIdentity: ([TimelineEntry], EntityDelta)]) {
    self.fixtures = fixtures
  }

  func count(for query: QueryIdentity) -> Int {
    fetchCounts[query, default: 0]
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    let query = ticket.binding.query
    fetchCounts[query, default: 0] += 1
    let pair = fixtures[query] ?? ([], EntityDelta())
    let batch = NormalizedBatch(
      entities: pair.1,
      patch: TimelinePatch(
        query: query, direction: ticket.direction,
        instructions: [.clear, .add(pair.0)]),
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

private actor SearchScrollStubImages: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) async throws -> LoadedImage {
    throw ImageLoadError.unavailable
  }
}

@MainActor
@Observable
private final class SingleTimelineHostState {
  var query: QueryIdentity
  var account: AccountRef

  init(query: QueryIdentity, account: AccountRef) {
    self.query = query
    self.account = account
  }
}

@MainActor
private struct SingleTimelineHostView: View {
  let state: SingleTimelineHostState
  let reader: TimelineReader
  let preferences: PreferencesModel
  let pool: InlinePlaybackPool

  var body: some View {
    NavigationStack {
      TimelinePageView(
        query: state.query,
        account: state.account,
        reader: reader,
        images: SearchScrollStubImages(),
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false)
      )
    }
    .transformEnvironment(\.readingServices) {
      $0.preferences = preferences
      $0.inlinePlaybackPool = pool
    }
    .environment(
      \.timelineFilters,
      TimelineFilters(account: state.account.id, revision: 1, rules: .empty, settled: true)
    )
    .environment(\.networkPath, NetworkPathState(generation: 1, isSatisfied: true))
    .environment(\.scenePhase, .active)
    .environment(\.timelinePageVisible, true)
    .environment(\.timelineOverlayPresented, false)
  }
}

@MainActor
@Observable
private final class SearchStackHostState {
  var selection: SearchSelection
  var topRequest: ReadingTopRequest?
  var navBarHidden = false
  let operationsByAccount: [AccountRef: MediaOperations]

  init(selection: SearchSelection, accounts: [AccountRef]) {
    self.selection = selection
    self.operationsByAccount = Dictionary(
      uniqueKeysWithValues: accounts.map { ($0, MediaOperations(owner: $0)) })
  }
}

@MainActor
private struct SearchStackHostView: View {
  let state: SearchStackHostState
  let reader: TimelineReader
  let preferences: PreferencesModel
  let pool: InlinePlaybackPool

  var body: some View {
    NavigationStack {
      SearchResultsStack(
        selection: state.selection,
        reader: reader,
        images: SearchScrollStubImages(),
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false)
      )
      .stackedTimelineNavigation(query: state.selection.query, account: state.selection.account)
      .navigationTitle("Search")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar(state.navBarHidden ? .hidden : .visible, for: .navigationBar)
    }
    .transformEnvironment(\.readingServices) {
      $0.preferences = preferences
      $0.inlinePlaybackPool = pool
      $0.mediaOperations = state.operationsByAccount[state.selection.account]
    }
    .environment(
      \.timelineFilters,
      TimelineFilters(
        account: state.selection.account.id, revision: 1, rules: .empty, settled: true)
    )
    .environment(\.networkPath, NetworkPathState(generation: 1, isSatisfied: true))
    .environment(\.scenePhase, .active)
    .environment(\.timelinePageVisible, true)
    .environment(\.timelineOverlayPresented, false)
    .environment(\.readingTopRequest, state.topRequest)
  }
}

@Suite(.serialized)
@MainActor
struct SearchCategoryScrollPositionTests {
  private let owner = AccountRef(
    id: AccountID(userID: "search-scroll-reader"), sessionGeneration: 1)

  private func findCollectionControllers(in root: UIViewController)
    -> [TimelineCollectionViewController]
  {
    var found: [TimelineCollectionViewController] = []
    if let controller = root as? TimelineCollectionViewController {
      found.append(controller)
    }
    for child in root.children {
      found.append(contentsOf: findCollectionControllers(in: child))
    }
    return found
  }

  private func makePosts(
    query: QueryIdentity, prefix: String, count: Int = 14
  ) -> ([TimelineEntry], EntityDelta) {
    let authorID = UserIdentity(userID: "author-\(prefix)")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Author \(prefix)")
    author.username = .value("author_\(prefix)")
    var entries: [TimelineEntry] = []
    var posts: [PostPatch] = []
    let body = String(repeating: "Line of search content for \(prefix). ", count: 12)
    for index in 0..<count {
      let postID = PostIdentity(postID: "\(prefix)-post-\(index)")
      let entryID = EntryIdentity(query: query, entryID: "entry-\(prefix)-\(index)")
      var patch = PostPatch(id: postID)
      patch.author = .value(authorID)
      patch.createdAt = .value(Date(timeIntervalSince1970: 1_700_000_000 - Double(index * 60)))
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: "[\(prefix) #\(index)] \(body)", textRevision: "rev-1", indexUnit: .utf16)))
      if index == 0 {
        patch.media = .value([
          Media(
            id: .remote("\(prefix)-media-0"), kind: .image,
            previewURL: URL(string: "https://pbs.twimg.com/media/\(prefix)-0.png"),
            alt: "Photo", width: 1200, height: 900, durationMilliseconds: nil, variants: [])
        ])
      }
      posts.append(patch)
      let sort = String(200_000 - index)
      entries.append(
        TimelineEntry(
          id: entryID, sortIndex: sort, content: .item(.post(.present(postID), repost: nil))))
    }
    var delta = EntityDelta()
    delta.users = [author]
    delta.posts = posts
    return (entries, delta)
  }

  private func mount<V: View>(_ view: V) throws -> (UIWindow, UIViewController, UIWindow?) {
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(rootView: view)
    window.rootViewController = host
    window.makeKeyAndVisible()
    return (window, host, previous)
  }

  private func visibleTop(of controller: TimelineCollectionViewController) -> CGFloat {
    controller.collectionView.contentOffset.y + controller.collectionView.adjustedContentInset.top
  }

  private func scrollToVisibleTop(
    _ targetVisibleTop: CGFloat, in controller: TimelineCollectionViewController, settle: Bool
  ) {
    controller.collectionView.layoutIfNeeded()
    let topInset = controller.collectionView.adjustedContentInset.top
    controller.scrollViewWillBeginDragging(controller.collectionView)
    controller.collectionView.setContentOffset(
      CGPoint(x: 0, y: targetVisibleTop - topInset), animated: false)
    controller.scrollViewDidScroll(controller.collectionView)
    if settle {
      controller.scrollViewDidEndDragging(controller.collectionView, willDecelerate: false)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func inPlaceQuerySwitchPreservesCachedViewportAfterSettledAndUnsettledScroll() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let photos = QueryIdentity(account: owner.id, timeline: .search, child: "image", filter: "cats")
    let videos = QueryIdentity(account: owner.id, timeline: .search, child: "video", filter: "cats")
    let source = SearchScrollScriptedSource([
      photos: makePosts(query: photos, prefix: "photo"),
      videos: makePosts(query: videos, prefix: "video"),
    ])
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let persistence = try await PersistenceActor.open(inMemory: true)
    let prefs = PreferencesModel(store: PreferenceStore(persistence: persistence))
    await prefs.loadDevice()
    let pool = InlinePlaybackPool()
    let state = SingleTimelineHostState(query: photos, account: owner)
    let (window, host, previous) = try mount(
      SingleTimelineHostView(state: state, reader: reader, preferences: prefs, pool: pool))
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    try await waitForNativeFrame {
      guard let c = findCollectionControllers(in: host).first else { return false }
      return c.currentInput?.query == photos && (c.currentInput?.rows.count ?? 0) >= 10
        && c.collectionView.contentSize.height > 1000
    }
    let controller = try #require(findCollectionControllers(in: host).first)

    // Scroll Photos to 143 pt, settle, switch to Videos, then back to Photos.
    scrollToVisibleTop(143, in: controller, settle: true)
    for _ in 0..<5 { try await nextNativeFrame() }
    #expect(abs(visibleTop(of: controller) - 143) <= 2)

    state.query = videos
    try await waitForNativeFrame {
      controller.currentInput?.query == videos && (controller.currentInput?.rows.count ?? 0) >= 10
    }
    state.query = photos
    try await waitForNativeFrame {
      controller.currentInput?.query == photos && (controller.currentInput?.rows.count ?? 0) >= 10
    }
    for _ in 0..<5 { try await nextNativeFrame() }
    #expect(abs(visibleTop(of: controller) - 143) <= 2)

    // Also verify switching WITHOUT calling scrollViewDidEndDragging first.
    scrollToVisibleTop(287, in: controller, settle: false)
    state.query = videos
    try await waitForNativeFrame {
      controller.currentInput?.query == videos && (controller.currentInput?.rows.count ?? 0) >= 10
    }
    state.query = photos
    try await waitForNativeFrame {
      controller.currentInput?.query == photos && (controller.currentInput?.rows.count ?? 0) >= 10
    }
    for _ in 0..<5 { try await nextNativeFrame() }
    #expect(abs(visibleTop(of: controller) - 287) <= 2)
  }

  private func controller(
    for query: QueryIdentity, in host: UIViewController
  ) -> TimelineCollectionViewController? {
    findCollectionControllers(in: host).first { $0.currentInput?.query == query }
  }

  @Test(.timeLimit(.minutes(1)))
  func searchResultsStackPreservesPerCategoryPositionsAndIsolatesQueryAndAccount() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let ownerB = AccountRef(id: AccountID(userID: "search-scroll-reader-b"), sessionGeneration: 1)
    let catsPhotos = QueryIdentity(
      account: owner.id, timeline: .search, child: "image", filter: "cats")
    let catsVideos = QueryIdentity(
      account: owner.id, timeline: .search, child: "video", filter: "cats")
    let dogsPhotos = QueryIdentity(
      account: owner.id, timeline: .search, child: "image", filter: "dogs")
    let ownerBCatsPhotos = QueryIdentity(
      account: ownerB.id, timeline: .search, child: "image", filter: "cats")
    let source = SearchScrollScriptedSource([
      catsPhotos: makePosts(query: catsPhotos, prefix: "cat-photo"),
      catsVideos: makePosts(query: catsVideos, prefix: "cat-video"),
      dogsPhotos: makePosts(query: dogsPhotos, prefix: "dog-photo"),
      ownerBCatsPhotos: makePosts(query: ownerBCatsPhotos, prefix: "other-cat-photo"),
    ])
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let persistence = try await PersistenceActor.open(inMemory: true)
    let prefs = PreferencesModel(store: PreferenceStore(persistence: persistence))
    await prefs.loadDevice()
    let pool = InlinePlaybackPool()
    let state = SearchStackHostState(
      selection: SearchSelection(query: catsPhotos, account: owner), accounts: [owner, ownerB])
    let (window, host, previous) = try mount(
      SearchStackHostView(state: state, reader: reader, preferences: prefs, pool: pool))
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    try await waitForNativeFrame {
      guard let c = controller(for: catsPhotos, in: host) else { return false }
      return (c.currentInput?.rows.count ?? 0) >= 10 && c.collectionView.contentSize.height > 1000
    }
    let photosController = try #require(controller(for: catsPhotos, in: host))
    scrollToVisibleTop(143, in: photosController, settle: false)
    #expect(abs(visibleTop(of: photosController) - 143) <= 2)

    // Switch to Videos (starts at top), scroll to 260 pt, then collapse nav bar.
    state.selection = SearchSelection(query: catsVideos, account: owner)
    try await waitForNativeFrame {
      guard let c = controller(for: catsVideos, in: host) else { return false }
      return (c.currentInput?.rows.count ?? 0) >= 10 && c.collectionView.contentSize.height > 1000
    }
    let videosController = try #require(controller(for: catsVideos, in: host))
    #expect(abs(visibleTop(of: videosController)) <= 2)
    scrollToVisibleTop(260, in: videosController, settle: true)
    state.navBarHidden = true
    for _ in 0..<4 { try await nextNativeFrame() }

    // Return to Photos while nav bar is hidden, then expand nav bar again: visibleTop stays 143 pt.
    state.selection = SearchSelection(query: catsPhotos, account: owner)
    try await waitForNativeFrame {
      photosController.currentInput?.isPageVisible == true
        && photosController.collectionView.superview === photosController.view
    }
    for _ in 0..<4 { try await nextNativeFrame() }
    #expect(abs(visibleTop(of: photosController) - 143) <= 2)
    state.navBarHidden = false
    for _ in 0..<6 { try await nextNativeFrame() }
    #expect(abs(visibleTop(of: photosController) - 143) <= 2)
    #expect(await source.count(for: catsPhotos) == 1)

    // Return to Videos: stays at 260 pt; explicit scroll-to-top affects only Videos, not Photos.
    state.selection = SearchSelection(query: catsVideos, account: owner)
    try await waitForNativeFrame {
      videosController.currentInput?.isPageVisible == true
        && videosController.collectionView.superview === videosController.view
    }
    for _ in 0..<4 { try await nextNativeFrame() }
    #expect(abs(visibleTop(of: videosController) - 260) <= 2)
    #expect(await source.count(for: catsVideos) == 1)

    state.topRequest = ReadingTopRequest(tab: .search, serial: 1)
    try await waitForNativeFrame { abs(visibleTop(of: videosController)) <= 2 }

    state.selection = SearchSelection(query: catsPhotos, account: owner)
    try await waitForNativeFrame {
      photosController.currentInput?.isPageVisible == true
        && photosController.collectionView.superview === photosController.view
    }
    for _ in 0..<4 { try await nextNativeFrame() }
    #expect(abs(visibleTop(of: photosController) - 143) <= 2)

    // New query "dogs" starts at 0 pt and does not inherit "cats" position.
    state.selection = SearchSelection(query: dogsPhotos, account: owner)
    try await waitForNativeFrame {
      guard let c = controller(for: dogsPhotos, in: host) else { return false }
      return (c.currentInput?.rows.count ?? 0) >= 10 && c.collectionView.contentSize.height > 1000
    }
    let dogsController = try #require(controller(for: dogsPhotos, in: host))
    for _ in 0..<4 { try await nextNativeFrame() }
    #expect(abs(visibleTop(of: dogsController)) <= 2)
    #expect(controller(for: catsPhotos, in: host) == nil)

    // Different account with same "cats" keyword starts at 0 pt.
    state.selection = SearchSelection(query: ownerBCatsPhotos, account: ownerB)
    try await waitForNativeFrame {
      guard let c = controller(for: ownerBCatsPhotos, in: host) else { return false }
      return (c.currentInput?.rows.count ?? 0) >= 10 && c.collectionView.contentSize.height > 1000
    }
    let otherController = try #require(controller(for: ownerBCatsPhotos, in: host))
    for _ in 0..<4 { try await nextNativeFrame() }
    #expect(abs(visibleTop(of: otherController)) <= 2)
  }

  /// Switching back to a kept category fades the one left out over it: its list stays on
  /// screen (not hidden, still in its view) until the fade is over and only then leaves, and
  /// its rows are told the page is hidden only then, so the switch reconfigures only the page
  /// shown. Coming back during the fade keeps the list where it was.
  @Test(.timeLimit(.minutes(1)))
  func keptCategoryLeftFadesOutBeforeItsListLeaves() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let photos = QueryIdentity(account: owner.id, timeline: .search, child: "image", filter: "cats")
    let videos = QueryIdentity(account: owner.id, timeline: .search, child: "video", filter: "cats")
    let source = SearchScrollScriptedSource([
      photos: makePosts(query: photos, prefix: "fade-photo"),
      videos: makePosts(query: videos, prefix: "fade-video"),
    ])
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let persistence = try await PersistenceActor.open(inMemory: true)
    let prefs = PreferencesModel(store: PreferenceStore(persistence: persistence))
    await prefs.loadDevice()
    let pool = InlinePlaybackPool()
    let state = SearchStackHostState(
      selection: SearchSelection(query: photos, account: owner), accounts: [owner])
    let (window, host, previous) = try mount(
      SearchStackHostView(state: state, reader: reader, preferences: prefs, pool: pool))
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    try await waitForNativeFrame {
      guard let c = controller(for: photos, in: host) else { return false }
      return (c.currentInput?.rows.count ?? 0) >= 10 && c.collectionView.contentSize.height > 1000
    }
    let photosController = try #require(controller(for: photos, in: host))
    state.selection = SearchSelection(query: videos, account: owner)
    try await waitForNativeFrame {
      guard let c = controller(for: videos, in: host) else { return false }
      return (c.currentInput?.rows.count ?? 0) >= 10 && c.collectionView.contentSize.height > 1000
    }
    let videosController = try #require(controller(for: videos, in: host))
    try await waitForNativeFrame { photosController.collectionView.superview == nil }
    scrollToVisibleTop(180, in: videosController, settle: true)

    // Back to the kept Photos: Videos is still drawn while it fades out.
    state.selection = SearchSelection(query: photos, account: owner)
    try await waitForNativeFrame { photosController.currentInput?.isPageVisible == true }
    #expect(videosController.currentInput?.isPageVisible == false)
    #expect(videosController.collectionView.superview === videosController.view)
    #expect(!videosController.view.isHidden && !videosController.collectionView.isHidden)
    #expect(!videosController.view.isUserInteractionEnabled)
    #expect(
      videosController.collectionView.visibleCells.contains {
        videosController.isVisibleCellStale($0)
      })
    #expect(photosController.collectionView.superview === photosController.view)

    // Returning to Videos during its fade keeps its list and position.
    state.selection = SearchSelection(query: videos, account: owner)
    try await waitForNativeFrame { videosController.currentInput?.isPageVisible == true }
    #expect(videosController.collectionView.superview === videosController.view)
    #expect(abs(visibleTop(of: videosController) - 180) <= 2)

    // Left for good: it leaves once the fade is over.
    state.selection = SearchSelection(query: photos, account: owner)
    try await waitForNativeFrame { photosController.currentInput?.isPageVisible == true }
    #expect(videosController.collectionView.superview === videosController.view)
    try await Task.sleep(for: .seconds(ReadingStyle.fadeDuration + 0.2))
    #expect(videosController.collectionView.superview == nil)
    #expect(videosController.view.isHidden)
    #expect(
      videosController.collectionView.visibleCells.allSatisfy {
        !videosController.isVisibleCellStale($0)
      })
  }

  @Test(.timeLimit(.minutes(1)))
  func searchResultsStackGalleryReturnPreservesScrollPosition() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let catsPhotos = QueryIdentity(
      account: owner.id, timeline: .search, child: "image", filter: "cats")
    let source = SearchScrollScriptedSource([
      catsPhotos: makePosts(query: catsPhotos, prefix: "gallery-cat")
    ])
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
    let persistence = try await PersistenceActor.open(inMemory: true)
    let prefs = PreferencesModel(store: PreferenceStore(persistence: persistence))
    await prefs.loadDevice()
    let pool = InlinePlaybackPool()
    let state = SearchStackHostState(
      selection: SearchSelection(query: catsPhotos, account: owner), accounts: [owner])
    let (window, host, previous) = try mount(
      SearchStackHostView(state: state, reader: reader, preferences: prefs, pool: pool))
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    try await waitForNativeFrame {
      guard let c = controller(for: catsPhotos, in: host) else { return false }
      return (c.currentInput?.rows.count ?? 0) >= 10 && c.collectionView.contentSize.height > 1000
    }
    let photosController = try #require(controller(for: catsPhotos, in: host))
    scrollToVisibleTop(143, in: photosController, settle: true)
    for _ in 0..<4 { try await nextNativeFrame() }

    let input = try #require(photosController.currentInput)
    let row = try #require(input.rows.first)
    let child = try #require(row.children.first)
    guard case .post(let post) = child.content, let postID = post.id else {
      Issue.record("Missing post in first row")
      return
    }
    let media = try #require(post.readingMedia.first)
    input.dependencies.onOpenMedia(
      post, media, nil, MediaPlaybackPlacement(entry: row.id, child: child.id, post: postID), false)
    try await waitForNativeFrame { photosController.presentedGalleryController != nil }

    let gallery = try #require(photosController.presentedGalleryController)
    gallery.bridge.onRequestDismiss?()
    try await waitForNativeFrame {
      photosController.presentedGalleryController == nil
        && photosController.currentInput?.galleryItem == nil
    }
    for _ in 0..<5 { try await nextNativeFrame() }
    #expect(abs(visibleTop(of: photosController) - 143) <= 2)
  }
}
