import AVFoundation
import AVKit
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

private actor GalleryHostScriptedSource: TimelineDataSource {
  private var deliveries: [([TimelineEntry], EntityDelta)]

  init(_ deliveries: [([TimelineEntry], EntityDelta)]) {
    self.deliveries = deliveries
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    let (entries, delta) =
      deliveries.count > 1 ? deliveries.removeFirst() : (deliveries.first ?? ([], EntityDelta()))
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

  func validate(_ lease: RequestLease) {}
  func release(_ lease: RequestLease) {}
}

private actor GalleryHostImages: ImageLoading {
  private let immediate: LoadedImage?

  init(immediate: LoadedImage? = nil) {
    self.immediate = immediate
  }

  func validateAccess(_ access: ImageAccess) {}

  func preview(_ request: ImageRequest) -> LoadedImage? { immediate }

  func load(_ request: ImageRequest) async throws -> LoadedImage {
    if let immediate { return immediate }
    throw ImageLoadError.unavailable
  }
}

@MainActor
@Observable
private final class GalleryHostState {
  var query: QueryIdentity
  var account: AccountRef
  var initialMedia: MediaRoute?
  var mediaGrid: Bool
  var viewportSize = CGSize(width: 390, height: 844)
  var operations: MediaOperations

  init(
    query: QueryIdentity,
    account: AccountRef,
    initialMedia: MediaRoute? = nil,
    mediaGrid: Bool = false
  ) {
    self.query = query
    self.account = account
    self.initialMedia = initialMedia
    self.mediaGrid = mediaGrid
    self.operations = MediaOperations(owner: account)
  }
}

@MainActor
private struct GalleryHostRootView: View {
  let state: GalleryHostState
  let reader: TimelineReader
  let model: TimelinePageModel
  let images: any ImageLoading
  let preferences: PreferencesModel
  let pool: InlinePlaybackPool
  let debugProbeSink: DebugProbeSink

  var body: some View {
    NavigationStack {
      TimelinePageView(
        query: state.query,
        account: state.account,
        reader: reader,
        images: images,
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
        initialMedia: state.initialMedia,
        model: model
      )
      .profileMediaGrid(state.mediaGrid)
    }
    .frame(width: state.viewportSize.width, height: state.viewportSize.height)
    .fixedSize()
    .transformEnvironment(\.readingServices) {
      $0.preferences = preferences
      $0.inlinePlaybackPool = pool
      $0.mediaOperations = state.operations
    }
    .transformEnvironment(\.readingDiagnostics) {
      $0.debugProbeSink = debugProbeSink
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
struct GalleryPresentationAppTests {
  private enum WaitError: Error { case timedOut(String) }

  private let owner = AccountRef(
    id: AccountID(userID: "gallery-host-reader"), sessionGeneration: 1)
  private let secondAccount = AccountRef(
    id: AccountID(userID: "gallery-host-reader-2"), sessionGeneration: 1)

  private func eventually(
    _ label: String,
    timeout: Duration = .seconds(5),
    _ condition: @escaping @MainActor () async throws -> Bool
  ) async throws {
    do {
      try await waitForNativeFrame(timeout: timeout, condition)
    } catch TestWaitFailure.timedOut {
      throw WaitError.timedOut(label)
    }
  }

  private func mountWindow<V: View>(_ rootView: V) throws -> (
    UIWindow, UIHostingController<V>, UIWindow?
  ) {
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(rootView: rootView)
    window.rootViewController = host
    window.makeKeyAndVisible()
    return (window, host, previousKey)
  }

  private func findCollectionController(in root: UIViewController)
    -> TimelineCollectionViewController?
  {
    if let controller = root as? TimelineCollectionViewController { return controller }
    for child in root.children {
      if let found = findCollectionController(in: child) { return found }
    }
    return nil
  }

  private func findZoomScrollViews(in view: UIView) -> [GalleryZoomingScrollView] {
    ((view as? GalleryZoomingScrollView).map { [$0] } ?? [])
      + view.subviews.flatMap { findZoomScrollViews(in: $0) }
  }

  private func findNavigationBars(in view: UIView) -> [UINavigationBar] {
    ((view as? UINavigationBar).map { [$0] } ?? [])
      + view.subviews.flatMap { findNavigationBars(in: $0) }
  }

  private func makeLoadedImage() throws -> LoadedImage {
    let context = try #require(
      unsafe CGContext(
        data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.85, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    let cgImage = try #require(context.makeImage())
    let url = try #require(URL(string: "https://pbs.twimg.com/media/gallery-host-photo.png"))
    let resource = try ImageVariantResolver.resolve(url)
    let candidate = try #require(resource.candidate(for: .large))
    return LoadedImage(
      decoded: try DecodedImage(
        image: cgImage, sourceWidth: 1200, sourceHeight: 900, requestedMaximumDimension: 1200),
      candidate: candidate,
      source: .memory)
  }

  private func makeTinyMP4File() throws -> URL {
    let encoded =
      "AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAAIZnJlZQAAA8dtZGF0AAACrQYF//+p3EXpvebZSLeWLNgg2SPu73gyNjQgLSBjb3JlIDE2NCByMzEwOCAzMWUxOWY5IC0gSC4yNjQvTVBFRy00IEFWQyBjb2RlYyAtIENvcHlsZWZ0IDIwMDMtMjAyMyAtIGh0dHA6Ly93d3cudmlkZW9sYW4ub3JnL3gyNjQuaHRtbCAtIG9wdGlvbnM6IGNhYmFjPTEgcmVmPTMgZGVibG9jaz0xOjA6MCBhbmFseXNlPTB4MzoweDExMyBtZT1oZXggc3VibWU9NyBwc3k9MSBwc3lfcmQ9MS4wMDowLjAwIG1peGVkX3JlZj0xIG1lX3JhbmdlPTE2IGNocm9tYV9tZT0xIHRyZWxsaXM9MSA4eDhkY3Q9MSBjcW09MCBkZWFkem9uZT0yMSwxMSBmYXN0X3Bza2lwPTEgY2hyb21hX3FwX29mZnNldD0tMiB0aHJlYWRzPTEgbG9va2FoZWFkX3RocmVhZHM9MSBzbGljZWRfdGhyZWFkcz0wIG5yPTAgZGVjaW1hdGU9MSBpbnRlcmxhY2VkPTAgYmx1cmF5X2NvbXBhdD0wIGNvbnN0cmFpbmVkX2ludHJhPTAgYmZyYW1lcz0zIGJfcHlyYW1pZD0yIGJfYWRhcHQ9MSBiX2JpYXM9MCBkaXJlY3Q9MSB3ZWlnaHRiPTEgb3Blbl9nb3A9MCB3ZWlnaHRwPTIga2V5aW50PTI1MCBrZXlpbnRfbWluPTQgc2NlbmVjdXQ9NDAgaW50cmFfcmVmcmVzaD0wIHJjX2xvb2thaGVhZD00MCByYz1jcmYgbWJ0cmVlPTEgY3JmPTIzLjAgcWNvbXA9MC42MCBxcG1pbj0wIHFwbWF4PTY5IHFwc3RlcD00IGlwX3JhdGlvPTEuNDAgYXE9MToxLjAwAIAAAAAgZYiEABL//ujJ/MspLmdQrkeXSKdpxzCPR0j/rkHZk/EAAAAJQZojbEEP/qqW3gIATGF2YzYxLjE5LjEwMQACMEAOAAAACEGeQXiCPwxZARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcAAAAIAZ5iakEPD0gBGCAHARggBwEYIAcBGCAHARggBwEYIAcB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"
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(
      "gallery-pres-video-\(UUID()).mp4")
    try #require(Data(base64Encoded: encoded)).write(to: file, options: .atomic)
    return file
  }

  private func makePreferences(autoplay: MediaAutoplay = .always) async throws -> PreferencesModel {
    let persistence = try await PersistenceActor.open(inMemory: true)
    let prefs = PreferencesModel(store: PreferenceStore(persistence: persistence))
    await prefs.loadDevice()
    prefs.set(.mediaAutoplay, value: autoplay.rawValue)
    await prefs.flush()
    return prefs
  }

  private func photoMedia(id: String, index: Int) -> Media {
    Media(
      id: .remote(id),
      kind: .image,
      previewURL: URL(string: "https://pbs.twimg.com/media/gallery-host-\(index).png"),
      alt: "Photo \(index)",
      width: 1200,
      height: 900,
      durationMilliseconds: nil,
      variants: [])
  }

  private func videoMedia(id: String) -> Media {
    Media(
      id: .remote(id),
      kind: .video,
      previewURL: URL(string: "https://pbs.twimg.com/media/gallery-host-video.png"),
      alt: "Video clip",
      width: 640,
      height: 360,
      durationMilliseconds: 1000,
      variants: [
        MediaVariant(
          url: URL(string: "https://video.twimg.com/gallery-host-\(id).mp4")!,
          contentType: "video/mp4",
          bitrate: 832_000)
      ])
  }

  private func makeFixtures(
    query: QueryIdentity,
    posts: [(id: String, text: String, media: [Media])]
  ) -> ([TimelineEntry], EntityDelta) {
    let authorID = UserIdentity(userID: "author-1")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Author One")
    author.username = .value("author1")
    var entries: [TimelineEntry] = []
    var postPatches: [PostPatch] = []
    for (index, item) in posts.enumerated() {
      let postID = PostIdentity(postID: item.id)
      let entryID = EntryIdentity(query: query, entryID: "entry-\(item.id)")
      var patch = PostPatch(id: postID)
      patch.author = .value(authorID)
      patch.createdAt = .value(Date(timeIntervalSince1970: 1_700_000_000 + Double(index * 60)))
      patch.content = .value(
        .plain(TextDocument(rawText: item.text, textRevision: "rev-\(item.id)", indexUnit: .utf16)))
      patch.media = .value(item.media)
      postPatches.append(patch)
      entries.append(
        TimelineEntry(
          id: entryID,
          sortIndex: "\(1000 - index)",
          content: .item(.post(.present(postID), repost: nil))))
    }
    var delta = EntityDelta()
    delta.users = [author]
    delta.posts = postPatches
    return (entries, delta)
  }

  private func openFirstPostMedia(
    in controller: TimelineCollectionViewController,
    mediaIndex: Int = 0
  ) throws -> (row: TimelineEntryRow, post: PostRowModel, origin: GalleryZoomOrigin) {
    let input = try #require(controller.currentInput)
    let row = try #require(input.rows.first)
    let child = try #require(row.children.first)
    guard case .post(let post) = child.content, let postID = post.id else {
      throw WaitError.timedOut("first row post")
    }
    let stateItem = TimelineRowStateKey.Item.entry(row.id, child: child.id)
    let isGrid =
      input.contents[.row(row.renderingIdentity)].map {
        if case .row(let payload) = $0 { payload.mediaGrid } else { false }
      } ?? false
    let origin = GalleryZoomOrigin(
      page: input.dependencies.zoomScope.id,
      owner: post.owner,
      entry: row.id,
      child: child.id,
      post: postID,
      rowStateKey: TimelineRowStateKey(item: stateItem, placement: .post(postID)),
      carouselMediaIDs: isGrid ? [] : post.media.map(\.id),
      scope: input.dependencies.zoomScope)
    let media = post.readingMedia[mediaIndex]
    let placement = MediaPlaybackPlacement(entry: row.id, child: child.id, post: postID)
    input.dependencies.onOpenMedia(post, media, origin, placement, false)
    return (row, post, origin)
  }

  @Test(.timeLimit(.minutes(1)))
  func multiPhotoCarouselZoomsBackToCurrentItemAndSyncsCarouselSelection() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "ranked")
    let photos = (1...4).map { photoMedia(id: "car-\($0)", index: $0) }
    let (entries, delta) = makeFixtures(
      query: query, posts: [("p-car", "Four photos in a carousel", photos)])
    let reader = TimelineReader(
      store: TimelineStore(),
      cache: try TimelineFileCache(root: root),
      source: GalleryHostScriptedSource([(entries, delta)]))
    let model = TimelinePageModel()
    let preferences = try await makePreferences(autoplay: .never)
    let pool = InlinePlaybackPool()
    let state = GalleryHostState(query: query, account: owner)
    let (window, host, previousKey) = try mountWindow(
      GalleryHostRootView(
        state: state, reader: reader, model: model,
        images: GalleryHostImages(immediate: try makeLoadedImage()),
        preferences: preferences, pool: pool, debugProbeSink: DebugProbeSink()))
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    try await eventually("carousel anchors registered") {
      guard let vc = self.findCollectionController(in: host),
        let input = vc.currentInput,
        let row = input.rows.first,
        let child = row.children.first,
        case .post(let post) = child.content,
        let postID = post.id
      else { return false }
      let firstID = ReadingZoomIdentity(
        page: input.dependencies.zoomScope.id, owner: post.owner, entry: row.id, child: child.id,
        post: postID, content: .media(photos[0].id))
      let thirdID = ReadingZoomIdentity(
        page: input.dependencies.zoomScope.id, owner: post.owner, entry: row.id, child: child.id,
        post: postID, content: .media(photos[2].id))
      return vc.galleryZoomRegistry.anchorView(for: firstID) != nil
        && vc.galleryZoomRegistry.anchorView(for: thirdID) != nil
    }

    let controller = try #require(findCollectionController(in: host))
    let (_, _, origin) = try openFirstPostMedia(in: controller, mediaIndex: 0)

    try await eventually("UIKit gallery presented with zoom transition") {
      guard let galleryVC = controller.presentedGalleryController else { return false }
      return galleryVC.presentingViewController != nil && !galleryVC.isBeingPresented
        && galleryVC.usesZoomTransition && galleryVC.preferredTransition != nil
    }

    let galleryVC = try #require(controller.presentedGalleryController)
    #expect(galleryVC.fallbackDismissPanRecognizer == nil)
    #expect(galleryVC.allowsInteractiveDismissNow)
    try await eventually("gallery navigation bar visible") {
      self.findNavigationBars(in: galleryVC.view).contains {
        !$0.isHidden && $0.alpha > 0 && $0.frame.height > 0
      }
    }

    // Swipe/advance to photo 3 inside the gallery.
    galleryVC.item.selectedID = photos[2].id
    let rowStateKey = try #require(origin.rowStateKey)
    try await eventually("rowState carousel selection synced to photo 3") {
      model.rowState.existingSelectedMedia(for: rowStateKey) == photos[2].id
    }

    // Dismiss gallery and verify zoom target resolves to photo 3's anchor.
    galleryVC.bridge.requestDismiss()
    try await eventually("gallery dismissed cleanly") {
      controller.presentedGalleryController == nil && controller.presentedViewController == nil
    }

    let expectedThird = origin.mediaIdentity(for: photos[2].id)
    #expect(controller.lastResolvedDismissZoom == .zoomTo(expectedThird))
    #expect(model.rowState.existingSelectedMedia(for: rowStateKey) == photos[2].id)
  }

  @Test(.timeLimit(.minutes(1)))
  func profileMediaGridMultiPhotoPostZoomsBackToOriginatingTile() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let query = QueryIdentity(
      account: owner.id, timeline: .user, owner: "author-1", child: ProfileSection.media.rawValue)
    let photos = (1...3).map { photoMedia(id: "grid-\($0)", index: $0) }
    let (entries, delta) = makeFixtures(
      query: query, posts: [("p-grid", "Profile grid multi-photo post", photos)])
    let reader = TimelineReader(
      store: TimelineStore(),
      cache: try TimelineFileCache(root: root),
      source: GalleryHostScriptedSource([(entries, delta)]))
    let model = TimelinePageModel()
    let preferences = try await makePreferences(autoplay: .never)
    let pool = InlinePlaybackPool()
    let state = GalleryHostState(query: query, account: owner, mediaGrid: true)
    let (window, host, previousKey) = try mountWindow(
      GalleryHostRootView(
        state: state, reader: reader, model: model,
        images: GalleryHostImages(immediate: try makeLoadedImage()),
        preferences: preferences, pool: pool, debugProbeSink: DebugProbeSink()))
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    try await eventually("grid tile registers anchors for all post attachments") {
      guard let vc = self.findCollectionController(in: host),
        let input = vc.currentInput,
        let row = input.rows.first,
        let child = row.children.first,
        case .post(let post) = child.content,
        let postID = post.id
      else { return false }
      let firstID = ReadingZoomIdentity(
        page: input.dependencies.zoomScope.id, owner: post.owner, entry: row.id, child: child.id,
        post: postID, content: .media(photos[0].id))
      let thirdID = ReadingZoomIdentity(
        page: input.dependencies.zoomScope.id, owner: post.owner, entry: row.id, child: child.id,
        post: postID, content: .media(photos[2].id))
      let firstAnchor = vc.galleryZoomRegistry.anchorView(for: firstID)
      let thirdAnchor = vc.galleryZoomRegistry.anchorView(for: thirdID)
      return firstAnchor != nil && firstAnchor === thirdAnchor
    }

    let controller = try #require(findCollectionController(in: host))
    let (_, _, origin) = try openFirstPostMedia(in: controller, mediaIndex: 0)

    try await eventually("grid gallery presented") {
      guard let galleryVC = controller.presentedGalleryController else { return false }
      return galleryVC.presentingViewController != nil && !galleryVC.isBeingPresented
        && galleryVC.usesZoomTransition
    }

    let galleryVC = try #require(controller.presentedGalleryController)
    galleryVC.item.selectedID = photos[2].id
    try await nextNativeFrame()

    galleryVC.bridge.requestDismiss()
    try await eventually("grid gallery dismissed") {
      controller.presentedGalleryController == nil && controller.presentedViewController == nil
    }

    #expect(controller.lastResolvedDismissZoom == .zoomTo(origin.mediaIdentity(for: photos[2].id)))
  }

  @Test(.timeLimit(.minutes(1)))
  func scrolledOffScreenAndQueryChangeFallBackWithoutZoomAndWithoutCrash() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "ranked")
    let posts: [(id: String, text: String, media: [Media])] = (0..<24).map { idx in
      let media = idx == 0 ? [photoMedia(id: "off-1", index: 1)] : []
      return (
        "p-off-\(idx)",
        "Post \(idx) with enough body text so scrolling pushes earlier rows completely out of the visible viewport.",
        media
      )
    }
    let (entries, delta) = makeFixtures(query: query, posts: posts)
    let reader = TimelineReader(
      store: TimelineStore(),
      cache: try TimelineFileCache(root: root),
      source: GalleryHostScriptedSource([(entries, delta)]))
    let model = TimelinePageModel()
    let preferences = try await makePreferences(autoplay: .never)
    let pool = InlinePlaybackPool()
    let state = GalleryHostState(query: query, account: owner)
    let (window, host, previousKey) = try mountWindow(
      GalleryHostRootView(
        state: state, reader: reader, model: model,
        images: GalleryHostImages(immediate: try makeLoadedImage()),
        preferences: preferences, pool: pool, debugProbeSink: DebugProbeSink()))
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    try await eventually("first post anchor mounted") {
      guard let vc = self.findCollectionController(in: host),
        let input = vc.currentInput,
        let row = input.rows.first,
        let child = row.children.first,
        case .post(let post) = child.content,
        let postID = post.id
      else { return false }
      let id = ReadingZoomIdentity(
        page: input.dependencies.zoomScope.id, owner: post.owner, entry: row.id, child: child.id,
        post: postID, content: .media(.remote("off-1")))
      return vc.galleryZoomRegistry.anchorView(for: id) != nil
    }

    let controller = try #require(findCollectionController(in: host))
    _ = try openFirstPostMedia(in: controller, mediaIndex: 0)

    try await eventually("offscreen test gallery presented") {
      guard let galleryVC = controller.presentedGalleryController else { return false }
      return galleryVC.presentingViewController != nil && !galleryVC.isBeingPresented
    }

    // Scroll row 0 completely offscreen while gallery is open.
    let bottomY = max(0, controller.collectionView.contentSize.height - 200)
    controller.collectionView.setContentOffset(CGPoint(x: 0, y: bottomY), animated: false)
    controller.collectionView.layoutIfNeeded()

    let galleryVC = try #require(controller.presentedGalleryController)
    let resolvedOnDismiss = controller.resolveGalleryZoomSourceView(
      for: galleryVC.item, isDismissing: true)
    #expect(resolvedOnDismiss == nil)
    #expect(controller.lastResolvedDismissZoom == .fallback)

    galleryVC.bridge.requestDismiss()
    try await eventually("offscreen gallery dismissed") {
      controller.presentedGalleryController == nil && controller.presentedViewController == nil
    }

    // Reopen at top, invalidate the page zoom scope (as a query change does), then close ->
    // falls back to non-zoom dismiss cleanly without crashing.
    controller.collectionView.setContentOffset(
      CGPoint(x: 0, y: -controller.collectionView.adjustedContentInset.top), animated: false)
    controller.collectionView.layoutIfNeeded()
    try await nextNativeFrame()

    let (_, _, reopenedOrigin) = try openFirstPostMedia(in: controller, mediaIndex: 0)
    try await eventually("gallery reopened before scope invalidation") {
      guard let vc = controller.presentedGalleryController else { return false }
      return vc.presentingViewController != nil && !vc.isBeingPresented
    }

    reopenedOrigin.scope?.invalidate()
    let reopenedVC = try #require(controller.presentedGalleryController)
    let resolvedAfterInvalidation = controller.resolveGalleryZoomSourceView(
      for: reopenedVC.item, isDismissing: true)
    #expect(resolvedAfterInvalidation == nil)
    #expect(controller.lastResolvedDismissZoom == .fallback)

    reopenedVC.bridge.requestDismiss()
    try await eventually("invalidated-scope gallery dismissed cleanly") {
      controller.presentedGalleryController == nil && controller.presentedViewController == nil
    }

    // Reopen once more and verify a controller page reset dismisses immediately.
    state.query = QueryIdentity(account: owner.id, timeline: .home, sort: "latest")
    try await nextNativeFrame()
    controller.resetStateForNewPage()
    try await eventually("page reset leaves no presented gallery") {
      controller.presentedGalleryController == nil && controller.presentedViewController == nil
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func galleryPausesExposureAndPlaybackRetainsViewportAcrossRotationAndResumes() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "ranked")
    let posts: [(id: String, text: String, media: [Media])] = (0..<18).map { idx in
      let media = idx == 5 ? [photoMedia(id: "rot-5", index: 5)] : []
      return (
        "p-rot-\(idx)",
        "Row \(idx) reading body text spanning multiple lines for scroll stability checks.",
        media
      )
    }
    let (entries, delta) = makeFixtures(query: query, posts: posts)
    let reader = TimelineReader(
      store: TimelineStore(),
      cache: try TimelineFileCache(root: root),
      source: GalleryHostScriptedSource([(entries, delta)]))
    let model = TimelinePageModel()
    let preferences = try await makePreferences(autoplay: .always)
    let pool = InlinePlaybackPool()
    let state = GalleryHostState(query: query, account: owner)
    let (window, host, previousKey) = try mountWindow(
      GalleryHostRootView(
        state: state, reader: reader, model: model,
        images: GalleryHostImages(immediate: try makeLoadedImage()),
        preferences: preferences, pool: pool, debugProbeSink: DebugProbeSink()))
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    try await eventually("rows loaded and laid out") {
      guard let vc = self.findCollectionController(in: host) else { return false }
      return vc.appliedItems.count >= 18 && vc.collectionView.contentSize.height > 900
    }

    let controller = try #require(findCollectionController(in: host))
    let targetOffset = CGPoint(x: 0, y: 420)
    controller.collectionView.setContentOffset(targetOffset, animated: false)
    controller.collectionView.layoutIfNeeded()
    try await nextNativeFrame()

    let anchorBefore = try #require(controller.captureCurrentVisualAnchor())
    let input = try #require(controller.currentInput)
    let row5 = try #require(input.rows.first { $0.id.entryID == "entry-p-rot-5" })
    let child5 = try #require(row5.children.first)
    guard case .post(let post5) = child5.content, let post5ID = post5.id else {
      throw WaitError.timedOut("row 5 post")
    }
    let origin = GalleryZoomOrigin(
      page: input.dependencies.zoomScope.id, owner: post5.owner, entry: row5.id, child: child5.id,
      post: post5ID,
      rowStateKey: .entry(row5.id, child: child5.id, placement: .post(post5ID)),
      carouselMediaIDs: [], scope: input.dependencies.zoomScope)

    input.dependencies.onOpenMedia(
      post5, post5.readingMedia[0], origin,
      MediaPlaybackPlacement(entry: row5.id, child: child5.id, post: post5ID), false)

    try await eventually("gallery open pauses exposure and inline playback") {
      guard let vc = controller.presentedGalleryController else { return false }
      return vc.presentingViewController != nil && !vc.isBeingPresented
        && controller.currentInput?.environment.inlinePlaybackEnabled == false
        && controller.inlinePlaybackCoordinator.isSuspended
    }

    // Rotate portrait -> landscape -> portrait while gallery is open.
    state.viewportSize = CGSize(width: 844, height: 390)
    for _ in 0..<2 { try await nextNativeFrame() }
    state.viewportSize = CGSize(width: 390, height: 844)
    for _ in 0..<2 { try await nextNativeFrame() }

    let galleryVC = try #require(controller.presentedGalleryController)
    galleryVC.bridge.requestDismiss()

    try await eventually("gallery close resumes exposure and inline playback") {
      controller.presentedGalleryController == nil && controller.presentedViewController == nil
        && controller.currentInput?.environment.inlinePlaybackEnabled == true
        && !controller.inlinePlaybackCoordinator.isSuspended
    }

    let anchorAfter = try #require(controller.captureCurrentVisualAnchor())
    #expect(anchorAfter.itemID == anchorBefore.itemID)
    #expect(abs(anchorAfter.intraRowOffset - anchorBefore.intraRowOffset) <= 24)
  }

  @Test(.timeLimit(.minutes(1)))
  func videoHandoffAndNativeFullScreenRoundTripKeepSameGalleryAndPlayer() async throws {
    let clipURL = try makeTinyMP4File()
    defer { try? FileManager.default.removeItem(at: clipURL) }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "ranked")
    let video = videoMedia(id: "vid-1")
    let (entries, delta) = makeFixtures(query: query, posts: [("p-vid", "Video post", [video])])
    let reader = TimelineReader(
      store: TimelineStore(),
      cache: try TimelineFileCache(root: root),
      source: GalleryHostScriptedSource([(entries, delta)]))
    let model = TimelinePageModel()
    let preferences = try await makePreferences(autoplay: .never)
    let pool = InlinePlaybackPool()
    let state = GalleryHostState(query: query, account: owner)
    let probe = DebugProbeSink(playbackURL: { _ in clipURL })
    let (window, host, previousKey) = try mountWindow(
      GalleryHostRootView(
        state: state, reader: reader, model: model,
        images: GalleryHostImages(immediate: try makeLoadedImage()),
        preferences: preferences, pool: pool, debugProbeSink: probe))
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    try await eventually("video row mounted") {
      guard let vc = self.findCollectionController(in: host) else { return false }
      return !vc.appliedItems.isEmpty && vc.currentInput?.rows.isEmpty == false
    }

    let controller = try #require(findCollectionController(in: host))
    let input = try #require(controller.currentInput)
    let firstRow = try #require(input.rows.first)
    let firstChild = try #require(firstRow.children.first)
    guard case .post(let firstPost) = firstChild.content, let firstPostID = firstPost.id else {
      throw WaitError.timedOut("video post")
    }
    let placement = MediaPlaybackPlacement(
      entry: firstRow.id, child: firstChild.id, post: firstPostID)
    let resumeScope = try #require(input.environment.mediaPlaybackResumeScope)
    let resumeContext = resumeScope.context(placement)
    // Seed a saved inline playback progress (paused = false, 0.35s) before opening gallery.
    _ = resumeContext.position(media: video, owner: owner)
    resumeContext.save(
      MediaPlaybackPosition(seconds: 0.35, paused: false), media: video, owner: owner)

    _ = try openFirstPostMedia(in: controller, mediaIndex: 0)

    try await eventually("gallery video player active", timeout: .seconds(10)) {
      guard let galleryVC = controller.presentedGalleryController,
        let playback = galleryVC.bridge.playback
      else { return false }
      return galleryVC.presentingViewController != nil && !galleryVC.isBeingPresented
        && playback.player != nil
    }

    let galleryVC = try #require(controller.presentedGalleryController)
    let playback = try #require(galleryVC.bridge.playback)
    let playerBeforeFullscreen = try #require(playback.player)
    let generation = playback.generation

    // Video page allows interactive dismiss normally, blocks during hold-rate and native fullscreen.
    #expect(galleryVC.allowsInteractiveDismissNow)
    playback.nativeFullScreenChanged(true, generation: generation)
    #expect(!galleryVC.allowsInteractiveDismissNow)

    // Present a covering full-screen VC on top of GalleryHostingController (simulating AVKit native fullscreen).
    let fakeFullScreen = UIViewController()
    fakeFullScreen.modalPresentationStyle = .fullScreen
    fakeFullScreen.view.backgroundColor = .black
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      galleryVC.present(fakeFullScreen, animated: false) { cont.resume() }
    }
    try await nextNativeFrame()

    // Covering VC must NOT dismiss or tear down the gallery or stop its player.
    #expect(controller.presentedGalleryController === galleryVC)
    #expect(playback.player === playerBeforeFullscreen)
    #expect(playback.nativeFullScreen)

    // Exit native fullscreen back to the exact same gallery and player.
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
      fakeFullScreen.dismiss(animated: false) { cont.resume() }
    }
    playback.nativeFullScreenChanged(false, generation: generation)
    try await nextNativeFrame()

    #expect(controller.presentedGalleryController === galleryVC)
    #expect(playback.player === playerBeforeFullscreen)
    #expect(galleryVC.allowsInteractiveDismissNow)

    // Manually pause in gallery and dismiss -> saved handoff keeps manual pause state.
    playerBeforeFullscreen.pause()
    playback.sceneChanged(.background)
    galleryVC.bridge.requestDismiss()
    try await eventually("video gallery dismissed") {
      controller.presentedGalleryController == nil && controller.presentedViewController == nil
    }

    let handedOff = resumeContext.position(media: video, owner: owner)
    #expect(handedOff?.paused == true)
    #expect(playback.player == nil)
  }

  @Test(.timeLimit(.minutes(1)))
  func mediaDeepLinkOpensWithoutZoomGatesZoomedPhotoAndDoesNotReopen() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let query = QueryIdentity(account: owner.id, timeline: .post, owner: "p-deep")
    let photo = photoMedia(id: "deep-1", index: 1)
    let (entries, delta) = makeFixtures(
      query: query, posts: [("p-deep", "Deep link post", [photo])])
    let reader = TimelineReader(
      store: TimelineStore(),
      cache: try TimelineFileCache(root: root),
      source: GalleryHostScriptedSource([(entries, delta)]))
    let model = TimelinePageModel()
    let preferences = try await makePreferences(autoplay: .never)
    let pool = InlinePlaybackPool()
    let state = GalleryHostState(query: query, account: owner, initialMedia: .photo(0))
    let (window, host, previousKey) = try mountWindow(
      GalleryHostRootView(
        state: state, reader: reader, model: model,
        images: GalleryHostImages(immediate: try makeLoadedImage()),
        preferences: preferences, pool: pool, debugProbeSink: DebugProbeSink()))
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    try await eventually("deep link gallery presented without zoom") {
      guard let vc = self.findCollectionController(in: host),
        let galleryVC = vc.presentedGalleryController
      else { return false }
      return galleryVC.presentingViewController != nil && !galleryVC.isBeingPresented
    }

    let controller = try #require(findCollectionController(in: host))
    let galleryVC = try #require(controller.presentedGalleryController)
    #expect(!galleryVC.usesZoomTransition)
    #expect(galleryVC.preferredTransition == nil)
    #expect(galleryVC.fallbackDismissPanRecognizer != nil)
    try await eventually("deep-link gallery navigation bar visible") {
      self.findNavigationBars(in: galleryVC.view).contains {
        !$0.isHidden && $0.alpha > 0 && $0.frame.height > 0
      }
    }
    #expect(galleryVC.item.zoomOrigin == nil)

    // Wait for photo zoom view to load and verify zoomed state blocks interactive dismiss.
    try await eventually("deep link photo ready to zoom") {
      self.findZoomScrollViews(in: galleryVC.view).first?.maximumZoomScale == 6
    }
    let zoomScrollView = try #require(findZoomScrollViews(in: galleryVC.view).first)
    #expect(galleryVC.allowsInteractiveDismissNow)

    zoomScrollView.reduceMotion = true
    zoomScrollView.performDoubleTap(at: CGPoint(x: 150, y: 150))
    #expect(abs(zoomScrollView.zoomScale - 3) < 0.01)
    #expect(!galleryVC.allowsInteractiveDismissNow)

    // Double-tap back to 1x re-enables interactive dismiss.
    zoomScrollView.performDoubleTap(at: CGPoint(x: 150, y: 150))
    #expect(abs(zoomScrollView.zoomScale - 1) < 0.01)
    #expect(galleryVC.allowsInteractiveDismissNow)

    // Dismiss and verify deep link does not reopen.
    galleryVC.bridge.requestDismiss()
    try await eventually("deep link gallery dismissed") {
      controller.presentedGalleryController == nil && controller.presentedViewController == nil
    }
    for _ in 0..<4 { try await nextNativeFrame() }
    #expect(controller.presentedGalleryController == nil)
  }

  @Test(.timeLimit(.minutes(1)))
  func accountSwitchDismissesGalleryAndReleasesControllerBridgeAndPlaybackModel() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "ranked")
    let photo = photoMedia(id: "acct-1", index: 1)
    let (entries, delta) = makeFixtures(query: query, posts: [("p-acct", "Account post", [photo])])
    let reader = TimelineReader(
      store: TimelineStore(),
      cache: try TimelineFileCache(root: root),
      source: GalleryHostScriptedSource([(entries, delta)]))
    let model = TimelinePageModel()
    let preferences = try await makePreferences(autoplay: .never)
    let pool = InlinePlaybackPool()
    let state = GalleryHostState(query: query, account: owner)
    let (window, host, previousKey) = try mountWindow(
      GalleryHostRootView(
        state: state, reader: reader, model: model,
        images: GalleryHostImages(immediate: try makeLoadedImage()),
        preferences: preferences, pool: pool, debugProbeSink: DebugProbeSink()))
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    try await eventually("account post mounted") {
      guard let vc = self.findCollectionController(in: host) else { return false }
      return !vc.appliedItems.isEmpty && vc.currentInput?.rows.isEmpty == false
    }

    let controller = try #require(findCollectionController(in: host))
    _ = try openFirstPostMedia(in: controller, mediaIndex: 0)

    try await eventually("gallery presented with playback bridge attached") {
      guard let vc = controller.presentedGalleryController else { return false }
      return vc.presentingViewController != nil && !vc.isBeingPresented
        && vc.bridge.playback != nil
    }

    weak var weakController: GalleryHostingController?
    weak var weakBridge: GalleryPresentationBridge?
    weak var weakPlayback: GalleryPlaybackModel?
    do {
      let galleryVC = try #require(controller.presentedGalleryController)
      weakController = galleryVC
      weakBridge = galleryVC.bridge
      weakPlayback = galleryVC.bridge.playback
    }
    #expect(weakController != nil)
    #expect(weakBridge != nil)
    #expect(weakPlayback != nil)

    // Switch account while gallery is open -> invalidate prior account operations and switch page.
    state.operations.invalidate()
    state.operations = MediaOperations(owner: secondAccount)
    state.account = secondAccount
    state.query = QueryIdentity(account: secondAccount.id, timeline: .home, sort: "ranked")

    try await eventually("account switch dismisses and releases gallery host and playback model") {
      controller.presentedGalleryController == nil && controller.presentedViewController == nil
        && weakController == nil && weakBridge == nil && weakPlayback == nil
    }
  }
}
