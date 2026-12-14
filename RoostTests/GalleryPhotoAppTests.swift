import Combine
import CoreGraphics
import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

private actor ScriptedGalleryImageLoader: ImageLoading {
  enum Event: Sendable, Equatable {
    case started(resourceIdentity: String, quality: ImageQuality, maximumDimension: Int)
  }

  nonisolated let events = TestEvents<Event>()
  private var pending: [Int: CheckedContinuation<LoadedImage, any Error>] = [:]
  private var immediate: [String: LoadedImage] = [:]
  private(set) var requests: [ImageRequest] = []

  func setImmediate(_ image: LoadedImage, for resourceIdentity: String) {
    immediate[resourceIdentity] = image
  }

  func validateAccess(_ access: ImageAccess) {}

  func preview(_ request: ImageRequest) -> LoadedImage? {
    immediate[request.resource.identity]
  }

  func load(_ request: ImageRequest) async throws -> LoadedImage {
    requests.append(request)
    let index = requests.count
    events.send(
      .started(
        resourceIdentity: request.resource.identity,
        quality: request.identity.quality,
        maximumDimension: request.maximumDimension))
    if let image = immediate[request.resource.identity] {
      return image
    }
    return try await withCheckedThrowingContinuation { continuation in
      pending[index] = continuation
    }
  }

  func complete(_ index: Int, image: LoadedImage) {
    pending.removeValue(forKey: index)?.resume(returning: image)
  }

  func fail(_ index: Int, error: any Error) {
    pending.removeValue(forKey: index)?.resume(throwing: error)
  }

  func finish() {
    let remaining = pending.values
    pending.removeAll()
    for continuation in remaining {
      continuation.resume(throwing: CancellationError())
    }
  }
}

@MainActor private final class GalleryPhotoViewportState: ObservableObject {
  @Published var size = CGSize(width: 390, height: 844)
  @Published var media: Media
  @Published var originalQuality = false
  @Published var dismissesByDrag = false

  init(media: Media) {
    self.media = media
  }
}

@MainActor private struct GalleryPhotoPageHost: View {
  @ObservedObject var state: GalleryPhotoViewportState
  let owner: AccountRef
  let loader: any ImageLoading
  let playback = GalleryPlaybackModel()
  let onSingleTap: () -> Void
  let onDragDismiss: () -> Void

  var body: some View {
    GalleryMediaPage(
      media: state.media,
      owner: owner,
      selection: GalleryItem(media: state.media, owner: owner),
      images: loader,
      environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
      playback: playback,
      originalQuality: $state.originalQuality,
      retry: {},
      dragDismiss: state.dismissesByDrag ? onDragDismiss : nil,
      toggleChrome: onSingleTap
    )
    .frame(width: state.size.width, height: state.size.height)
    .fixedSize()
  }
}

@Suite(.serialized) @MainActor struct GalleryPhotoAppTests {
  private enum Failure: Error { case timedOut(String) }

  private func eventually(
    _ name: String, _ condition: @escaping @MainActor () -> Bool
  ) async throws {
    do { try await waitForNativeFrame { condition() } } catch TestWaitFailure.timedOut {
      throw Failure.timedOut(name)
    }
  }

  private func photoMedia(
    id: String, urlString: String, width: Int = 1200, height: Int = 1200
  ) -> Media {
    Media(
      id: .remote(id),
      kind: .image,
      previewURL: URL(string: urlString),
      alt: "Synthetic photo \(id)",
      width: width,
      height: height,
      durationMilliseconds: nil,
      variants: [])
  }

  private func makeLoadedImage(
    urlString: String, width: Int = 1200, height: Int = 1200,
    quality: ImageQuality = .large, source: ImageLoadSource = .memory
  ) throws -> LoadedImage {
    let context = try #require(
      unsafe CGContext(
        data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    let cgImage = try #require(context.makeImage())
    let resource = try ImageVariantResolver.resolve(try #require(URL(string: urlString)))
    let candidate = try #require(resource.candidate(for: quality))
    return LoadedImage(
      decoded: try DecodedImage(
        image: cgImage, sourceWidth: width, sourceHeight: height,
        requestedMaximumDimension: max(width, height)),
      candidate: candidate,
      source: source)
  }

  private func zoomScrollViews(in view: UIView) -> [GalleryZoomingScrollView] {
    ((view as? GalleryZoomingScrollView).map { [$0] } ?? [])
      + view.subviews.flatMap { zoomScrollViews(in: $0) }
  }

  private func pagingScrollViews(in view: UIView) -> [GalleryPagingScrollView] {
    ((view as? GalleryPagingScrollView).map { [$0] } ?? [])
      + view.subviews.flatMap { pagingScrollViews(in: $0) }
  }

  private func mountWindow<Content: View>(
    rootView: Content
  ) throws -> (UIWindow, UIHostingController<Content>, UIWindow?) {
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(rootView: rootView)
    window.rootViewController = host
    window.makeKeyAndVisible()
    return (window, host, previousKey)
  }

  @Test func photoCannotZoomBeforeLoadAndPreservesZoomAcrossOriginalQualityAndSourceReset()
    async throws
  {
    let firstURL = "https://pbs.twimg.com/media/synthetic-zoom-1.png"
    let secondURL = "https://pbs.twimg.com/media/synthetic-zoom-2.png"
    let firstIdentity = try ImageVariantResolver.resolve(try #require(URL(string: firstURL)))
      .identity
    let secondIdentity = try ImageVariantResolver.resolve(try #require(URL(string: secondURL)))
      .identity
    let first = photoMedia(id: "photo-1", urlString: firstURL, width: 1200, height: 800)
    let second = photoMedia(id: "photo-2", urlString: secondURL, width: 1200, height: 800)
    let owner = AccountRef(id: AccountID(userID: "synthetic-photo-zoom"), sessionGeneration: 1)
    let loader = ScriptedGalleryImageLoader()
    let state = GalleryPhotoViewportState(media: first)
    let (window, _, previousKey) = try mountWindow(
      rootView: GalleryPhotoPageHost(
        state: state, owner: owner, loader: loader, onSingleTap: {}, onDragDismiss: {}))
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
      Task { await loader.finish() }
    }

    _ = try await loader.events.next { event in
      if case .started(let identity, _, _) = event { identity == firstIdentity } else { false }
    }
    try await eventually("zoom scroll view mounted before load") {
      !self.zoomScrollViews(in: window).isEmpty
    }
    let scrollView = try #require(zoomScrollViews(in: window).first)
    #expect(scrollView.minimumZoomScale == 1)
    #expect(scrollView.maximumZoomScale == 1)
    #expect(scrollView.zoomScale == 1)
    #expect(scrollView.delegate?.viewForZooming?(in: scrollView) == nil)
    scrollView.performDoubleTap(at: CGPoint(x: 100, y: 100))
    #expect(scrollView.zoomScale == 1)

    await loader.complete(
      1, image: try makeLoadedImage(urlString: firstURL, width: 1200, height: 800, quality: .large))
    try await eventually("zoom unlocked after load") {
      scrollView.maximumZoomScale == 6 && scrollView.imageView.image != nil
    }
    #expect(scrollView.delegate?.viewForZooming?(in: scrollView) === scrollView.imageView)

    scrollView.reduceMotion = true
    scrollView.performDoubleTap(at: CGPoint(x: 195, y: 130))
    #expect(abs(scrollView.zoomScale - 3) < 0.01)

    // Upgrading to original quality keeps current pixels and zoom intact.
    state.originalQuality = true
    _ = try await loader.events.next { event in
      if case .started(let identity, let quality, _) = event {
        identity == firstIdentity && quality == .original
      } else {
        false
      }
    }
    await loader.complete(
      2,
      image: try makeLoadedImage(urlString: firstURL, width: 1200, height: 800, quality: .original))
    for _ in 0..<2 { try await nextNativeFrame() }
    #expect(abs(scrollView.zoomScale - 3) < 0.01)

    // Switching to another unloaded source resets zoom and re-locks maximumZoomScale.
    state.media = second
    _ = try await loader.events.next { event in
      if case .started(let identity, _, _) = event { identity == secondIdentity } else { false }
    }
    try await eventually("zoom reset on new unloaded source") {
      abs(scrollView.zoomScale - 1) < 0.01 && scrollView.maximumZoomScale == 1
    }
    await loader.fail(3, error: ImageLoadError.unavailable)
    for _ in 0..<2 { try await nextNativeFrame() }
    #expect(abs(scrollView.zoomScale - 1) < 0.01 && scrollView.maximumZoomScale == 1)
  }

  @Test func doubleTapCentersTappedPointAndSingleTapRequiresDoubleTapToFail() async throws {
    let urlString = "https://pbs.twimg.com/media/synthetic-double-tap.png"
    let media = photoMedia(id: "photo-dt", urlString: urlString, width: 1200, height: 1200)
    let owner = AccountRef(id: AccountID(userID: "synthetic-double-tap"), sessionGeneration: 1)
    let loader = ScriptedGalleryImageLoader()
    await loader.setImmediate(
      try makeLoadedImage(urlString: urlString, width: 1200, height: 1200),
      for: try ImageVariantResolver.resolve(try #require(URL(string: urlString))).identity)
    let state = GalleryPhotoViewportState(media: media)
    let (window, _, previousKey) = try mountWindow(
      rootView: GalleryPhotoPageHost(
        state: state, owner: owner, loader: loader, onSingleTap: {}, onDragDismiss: {}))
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    try await eventually("loaded square photo laid out") {
      guard let scrollView = self.zoomScrollViews(in: window).first else { return false }
      return scrollView.maximumZoomScale == 6 && abs(scrollView.bounds.width - 390) < 1
        && abs(scrollView.fittedImageSize.width - 390) < 1
    }
    let scrollView = try #require(zoomScrollViews(in: window).first)
    #expect(scrollView.doubleTapRecognizer.numberOfTapsRequired == 2)
    #expect(scrollView.singleTapRecognizer.numberOfTapsRequired == 1)
    let singleDelegate = try #require(scrollView.singleTapRecognizer.delegate)
    #expect(
      singleDelegate.gestureRecognizer?(
        scrollView.singleTapRecognizer, shouldRequireFailureOf: scrollView.doubleTapRecognizer)
        == true)
    #expect(
      singleDelegate.gestureRecognizer?(
        scrollView.doubleTapRecognizer, shouldRequireFailureOf: scrollView.singleTapRecognizer)
        == false)

    // With Reduce Motion enabled, double-tap zooms without Core Animation transitions.
    scrollView.reduceMotion = true
    let tapPoint = CGPoint(x: 97.5, y: 195)
    scrollView.performDoubleTap(at: tapPoint)
    #expect(abs(scrollView.zoomScale - 3) < 0.01)
    #expect(scrollView.imageView.layer.animationKeys()?.isEmpty != false)

    let screenX = tapPoint.x * scrollView.zoomScale - scrollView.contentOffset.x
    let screenY = tapPoint.y * scrollView.zoomScale - scrollView.contentOffset.y
    #expect(abs(screenX - scrollView.bounds.width / 2) < 1)
    #expect(abs(screenY - scrollView.bounds.height / 2) < 1)

    // Second double-tap restores 1x centered layout.
    scrollView.performDoubleTap(at: .zero)
    #expect(abs(scrollView.zoomScale - 1) < 0.01)
    let expectedInsetY = (844 - 390) / 2.0
    #expect(abs(scrollView.contentInset.top - expectedInsetY) < 1)
    #expect(abs(scrollView.contentOffset.y + expectedInsetY) < 1)
  }

  @Test func viewportResizeKeepsZoomedPhotoWithinValidBounds() async throws {
    let urlString = "https://pbs.twimg.com/media/synthetic-resize.png"
    let media = photoMedia(id: "photo-resize", urlString: urlString, width: 1200, height: 1200)
    let owner = AccountRef(id: AccountID(userID: "synthetic-resize"), sessionGeneration: 1)
    let loader = ScriptedGalleryImageLoader()
    await loader.setImmediate(
      try makeLoadedImage(urlString: urlString, width: 1200, height: 1200),
      for: try ImageVariantResolver.resolve(try #require(URL(string: urlString))).identity)
    let state = GalleryPhotoViewportState(media: media)
    let (window, _, previousKey) = try mountWindow(
      rootView: GalleryPhotoPageHost(
        state: state, owner: owner, loader: loader, onSingleTap: {}, onDragDismiss: {}))
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    try await eventually("portrait photo ready") {
      guard let scrollView = self.zoomScrollViews(in: window).first else { return false }
      return scrollView.maximumZoomScale == 6 && abs(scrollView.bounds.width - 390) < 1
    }
    let scrollView = try #require(zoomScrollViews(in: window).first)
    scrollView.reduceMotion = true
    scrollView.performDoubleTap(at: CGPoint(x: 350, y: 350))
    #expect(abs(scrollView.zoomScale - 3) < 0.01)

    // Rotate / resize viewport to landscape.
    state.size = CGSize(width: 844, height: 390)
    try await eventually("landscape viewport applied") {
      abs(scrollView.bounds.width - 844) < 1 && abs(scrollView.bounds.height - 390) < 1
    }
    #expect(abs(scrollView.zoomScale - 3) < 0.01)
    let landscapeRange = GalleryPhotoZoomPolicy.offsetRange(
      viewport: scrollView.bounds.size, fittedSize: scrollView.fittedImageSize,
      zoomScale: scrollView.zoomScale)
    #expect(scrollView.contentOffset.x >= landscapeRange.minX - 1)
    #expect(scrollView.contentOffset.x <= landscapeRange.maxX + 1)
    #expect(scrollView.contentOffset.y >= landscapeRange.minY - 1)
    #expect(scrollView.contentOffset.y <= landscapeRange.maxY + 1)
  }

  @Test func pagingAwayResetsZoomAndDragDismissFollowsEnvironment() async throws {
    let firstURL = "https://pbs.twimg.com/media/synthetic-page-1.png"
    let secondURL = "https://pbs.twimg.com/media/synthetic-page-2.png"
    let first = photoMedia(id: "page-1", urlString: firstURL, width: 1200, height: 1200)
    let second = photoMedia(id: "page-2", urlString: secondURL, width: 1200, height: 1200)
    let owner = AccountRef(id: AccountID(userID: "synthetic-paging-photo"), sessionGeneration: 1)
    let loader = ScriptedGalleryImageLoader()
    await loader.setImmediate(
      try makeLoadedImage(urlString: firstURL),
      for: try ImageVariantResolver.resolve(try #require(URL(string: firstURL))).identity)
    await loader.setImmediate(
      try makeLoadedImage(urlString: secondURL),
      for: try ImageVariantResolver.resolve(try #require(URL(string: secondURL))).identity)
    let gallery = GalleryItem(media: first, owner: owner, collection: [first, second])
    let (window, _, previousKey) = try mountWindow(
      rootView: MediaGalleryView(
        item: gallery, images: loader,
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false)
      )
      .environment(\.galleryDismissesByDrag, true))
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    try await eventually("first paged photo scroll view ready") {
      self.zoomScrollViews(in: window).contains {
        $0.maximumZoomScale == 6 && $0.neighbors == .init(hasPrevious: false, hasNext: true)
      }
    }
    let firstScrollView = try #require(
      zoomScrollViews(in: window).first { $0.neighbors == .init(hasPrevious: false, hasNext: true) }
    )
    #expect(firstScrollView.allowsDragDismiss)

    let requestCountBeforeChromeToggle = await loader.requests.count
    firstScrollView.reduceMotion = true
    firstScrollView.performDoubleTap(at: CGPoint(x: 195, y: 195))
    #expect(abs(firstScrollView.zoomScale - 3) < 0.01)

    // Toggling chrome keeps the full-canvas request size unchanged.
    firstScrollView.onSingleTap?()
    for _ in 0..<2 { try await nextNativeFrame() }
    #expect(await loader.requests.count == requestCountBeforeChromeToggle)
    #expect(abs(firstScrollView.zoomScale - 3) < 0.01)

    // Paging away resets the zoomed page so returning shows it unzoomed.
    gallery.selectedID = second.id
    try await eventually("first page resets zoom after paging away") {
      abs(firstScrollView.zoomScale - 1) < 0.01
    }
    gallery.selectedID = first.id
    for _ in 0..<2 { try await nextNativeFrame() }
    #expect(abs(firstScrollView.zoomScale - 1) < 0.01)

    // Verify ancestor dismiss guard recognizer coordinates with inner pan and ancestor pans.
    let guardDelegate = try #require(firstScrollView.zoomedDismissGuardRecognizer.delegate)
    #expect(
      guardDelegate.gestureRecognizer?(
        firstScrollView.zoomedDismissGuardRecognizer,
        shouldRecognizeSimultaneouslyWith: firstScrollView.panGestureRecognizer) == true)
    let ancestorPan = UIPanGestureRecognizer()
    window.addGestureRecognizer(ancestorPan)
    defer { window.removeGestureRecognizer(ancestorPan) }
    #expect(
      guardDelegate.gestureRecognizer?(
        firstScrollView.zoomedDismissGuardRecognizer,
        shouldBeRequiredToFailBy: ancestorPan) == true)

    // Verify continuous edge handoff through the UIKit paging scroll view commits the next page.
    let pager = try #require(pagingScrollViews(in: window).first)
    let handoff = try #require(pager.handoffTarget)
    handoff.updateEdgeHandoff(deltaX: 160)
    #expect(pager.contentOffset.x > 100)
    handoff.finishEdgeHandoff(deltaX: 160, velocityX: -450, animated: false)
    try await eventually("edge handoff advances gallery selection") {
      gallery.selectedID == second.id
    }
  }

  @Test func galleryWithZoomTransitionDisablesCustomDragDismiss() async throws {
    let urlString = "https://pbs.twimg.com/media/synthetic-zoom-transition.png"
    let media = photoMedia(id: "photo-zt", urlString: urlString)
    let owner = AccountRef(id: AccountID(userID: "synthetic-zt"), sessionGeneration: 1)
    let loader = ScriptedGalleryImageLoader()
    await loader.setImmediate(
      try makeLoadedImage(urlString: urlString),
      for: try ImageVariantResolver.resolve(try #require(URL(string: urlString))).identity)
    let (window, _, previousKey) = try mountWindow(
      rootView: MediaGalleryView(
        item: GalleryItem(media: media, owner: owner),
        images: loader,
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false)
      )
      .environment(\.galleryDismissesByDrag, false))
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    try await eventually("scroll view mounted without custom drag dismiss") {
      self.zoomScrollViews(in: window).first?.maximumZoomScale == 6
    }
    let scrollView = try #require(zoomScrollViews(in: window).first)
    #expect(!scrollView.allowsDragDismiss)
  }
}
