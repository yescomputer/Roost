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

private actor SearchGalleryScriptedSource: TimelineDataSource {
  private let deliveries: [([TimelineEntry], EntityDelta)]
  private var index = 0

  init(_ deliveries: [([TimelineEntry], EntityDelta)]) {
    self.deliveries = deliveries
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    let pair = deliveries[min(index, max(0, deliveries.count - 1))]
    if index + 1 < deliveries.count { index += 1 }
    let batch = NormalizedBatch(
      entities: pair.1,
      patch: TimelinePatch(
        query: ticket.binding.query, direction: ticket.direction,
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

private actor SearchGalleryStubImages: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) async throws -> LoadedImage {
    throw ImageLoadError.unavailable
  }
}

@MainActor
@Observable
private final class SearchGalleryHostState {
  var text = "cats"
  var searchPresented = false
  let query: QueryIdentity
  let account: AccountRef
  let operations: MediaOperations

  init(query: QueryIdentity, account: AccountRef) {
    self.query = query
    self.account = account
    self.operations = MediaOperations(owner: account)
  }
}

@MainActor
private struct SearchGalleryHostView: View {
  @Bindable var state: SearchGalleryHostState
  let reader: TimelineReader
  let model: TimelinePageModel
  let preferences: PreferencesModel
  let pool: InlinePlaybackPool

  var body: some View {
    NavigationStack {
      TimelinePageView(
        query: state.query,
        account: state.account,
        reader: reader,
        images: SearchGalleryStubImages(),
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
        model: model
      )
      .searchable(text: $state.text, isPresented: $state.searchPresented, prompt: "Search")
    }
    .transformEnvironment(\.readingServices) {
      $0.preferences = preferences
      $0.inlinePlaybackPool = pool
      $0.mediaOperations = state.operations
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

@Suite(.serialized)
@MainActor
struct SearchGalleryPresentationTests {
  private let owner = AccountRef(
    id: AccountID(userID: "search-gallery-reader"), sessionGeneration: 1)

  private func findCollectionController(in root: UIViewController)
    -> TimelineCollectionViewController?
  {
    if let controller = root as? TimelineCollectionViewController { return controller }
    for child in root.children {
      if let found = findCollectionController(in: child) { return found }
    }
    return nil
  }

  private func makeFixture(query: QueryIdentity) -> ([TimelineEntry], EntityDelta) {
    let authorID = UserIdentity(userID: "author-1")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Author One")
    author.username = .value("author1")
    let postID = PostIdentity(postID: "p-1")
    let entryID = EntryIdentity(query: query, entryID: "entry-p-1")
    let photo = Media(
      id: .remote("photo-1"), kind: .image,
      previewURL: URL(string: "https://pbs.twimg.com/media/search-gallery-1.png"),
      alt: "Photo 1", width: 1200, height: 900, durationMilliseconds: nil, variants: [])
    var patch = PostPatch(id: postID)
    patch.author = .value(authorID)
    patch.createdAt = .value(Date(timeIntervalSince1970: 1_700_000_000))
    patch.content = .value(
      .plain(TextDocument(rawText: "Search result", textRevision: "rev-1", indexUnit: .utf16)))
    patch.media = .value([photo])
    var delta = EntityDelta()
    delta.users = [author]
    delta.posts = [patch]
    let entry = TimelineEntry(
      id: entryID, sortIndex: "1000", content: .item(.post(.present(postID), repost: nil)))
    return ([entry], delta)
  }

  private func openFirstMedia(in controller: TimelineCollectionViewController) throws {
    let input = try #require(controller.currentInput)
    let row = try #require(input.rows.first)
    let child = try #require(row.children.first)
    guard case .post(let post) = child.content, let postID = post.id else {
      Issue.record("Missing post in first row")
      return
    }
    let media = try #require(post.readingMedia.first)
    let placement = MediaPlaybackPlacement(entry: row.id, child: child.id, post: postID)
    input.dependencies.onOpenMedia(post, media, nil, placement, false)
  }

  private func mount(
    _ state: SearchGalleryHostState,
    reader: TimelineReader,
    model: TimelinePageModel,
    preferences: PreferencesModel,
    pool: InlinePlaybackPool
  ) throws -> (UIWindow, UIViewController, UIWindow?) {
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: SearchGalleryHostView(
        state: state, reader: reader, model: model, preferences: preferences, pool: pool))
    window.rootViewController = host
    window.makeKeyAndVisible()
    return (window, host, previous)
  }

  @Test(.timeLimit(.minutes(1)))
  func openingMediaWhileSearchControllerIsActivePresentsImmediatelyAndRestoresPlayback()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(account: owner.id, timeline: .search, child: "image", filter: "cats")
    let (entries, delta) = makeFixture(query: query)
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: SearchGalleryScriptedSource([(entries, delta)]))
    let model = TimelinePageModel()
    let persistence = try await PersistenceActor.open(inMemory: true)
    let prefs = PreferencesModel(store: PreferenceStore(persistence: persistence))
    await prefs.loadDevice()
    let pool = InlinePlaybackPool()
    let state = SearchGalleryHostState(query: query, account: owner)
    let (window, host, previous) = try mount(
      state, reader: reader, model: model, preferences: prefs, pool: pool)
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    try await waitForNativeFrame {
      guard let c = findCollectionController(in: host) else { return false }
      return !(c.currentInput?.rows.isEmpty ?? true)
    }
    let controller = try #require(findCollectionController(in: host))

    // Activate search controller (simulating search bar presented while viewing results).
    state.searchPresented = true
    try await waitForNativeFrame {
      guard let sc = controller.presentedViewController as? UISearchController else { return false }
      return !sc.isBeingPresented && sc.transitionCoordinator == nil
        && controller.transitionCoordinator == nil
    }

    try openFirstMedia(in: controller)
    try await waitForNativeFrame {
      controller.presentedGalleryController != nil || controller.currentInput?.galleryItem == nil
    }

    #expect(controller.presentedGalleryController != nil)
    #expect(controller.presentedGalleryController?.presentingViewController != nil)

    // Dismiss gallery and verify inline playback is re-enabled and search text preserved.
    let gallery = try #require(controller.presentedGalleryController)
    gallery.bridge.onRequestDismiss?()
    try await waitForNativeFrame {
      controller.presentedGalleryController == nil
        && controller.currentInput?.galleryItem == nil
        && controller.currentInput?.environment.inlinePlaybackEnabled == true
    }
    #expect(state.text == "cats")

    // Dismissing search keeps the submitted query text intact and does not reopen the gallery.
    state.searchPresented = false
    try await waitForNativeFrame { controller.presentedViewController == nil }
    #expect(state.text == "cats")
    #expect(controller.presentedGalleryController == nil)
  }

  @Test(.timeLimit(.minutes(1)))
  func blockedGalleryByNonSearchModalClearsPendingItemAndDoesNotPopUpLate() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(account: owner.id, timeline: .search, child: "image", filter: "cats")
    let (entries, delta) = makeFixture(query: query)
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: SearchGalleryScriptedSource([(entries, delta)]))
    let model = TimelinePageModel()
    let persistence = try await PersistenceActor.open(inMemory: true)
    let prefs = PreferencesModel(store: PreferenceStore(persistence: persistence))
    await prefs.loadDevice()
    let pool = InlinePlaybackPool()
    let state = SearchGalleryHostState(query: query, account: owner)
    let (window, host, previous) = try mount(
      state, reader: reader, model: model, preferences: prefs, pool: pool)
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    try await waitForNativeFrame {
      guard let c = findCollectionController(in: host) else { return false }
      return !(c.currentInput?.rows.isEmpty ?? true)
    }
    let controller = try #require(findCollectionController(in: host))

    let blocker = UIViewController()
    controller.present(blocker, animated: false)
    try await waitForNativeFrame { controller.presentedViewController === blocker }

    try openFirstMedia(in: controller)
    try await waitForNativeFrame {
      controller.currentInput?.galleryItem == nil
        && controller.currentInput?.environment.inlinePlaybackEnabled == true
    }
    #expect(controller.presentedGalleryController == nil)

    // Dismissing the unrelated modal must NOT pop up the old gallery.
    blocker.dismiss(animated: false)
    for _ in 0..<10 { try await nextNativeFrame() }
    #expect(controller.presentedGalleryController == nil)
    #expect(controller.currentInput?.galleryItem == nil)
  }
}
