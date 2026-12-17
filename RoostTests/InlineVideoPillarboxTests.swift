import AVFoundation
import CoreGraphics
import Foundation
import RoostApplication
import RoostDiagnostics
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

private actor VideoPillarboxSource: TimelineDataSource {
  private let entries: [TimelineEntry]
  private let delta: EntityDelta

  init(entries: [TimelineEntry], delta: EntityDelta) {
    self.entries = entries
    self.delta = delta
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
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

private actor SolidPosterImageLoader: ImageLoading {
  private let image: CGImage

  init(image: CGImage) {
    self.image = image
  }

  func validateAccess(_ access: ImageAccess) {}

  func preview(_ request: ImageRequest) -> LoadedImage? {
    guard let candidate = request.resource.candidates.first,
      let decoded = try? DecodedImage(
        image: image, sourceWidth: image.width, sourceHeight: image.height,
        requestedMaximumDimension: max(image.width, image.height))
    else { return nil }
    return LoadedImage(decoded: decoded, candidate: candidate, source: .memory)
  }

  func load(_ request: ImageRequest) async throws -> LoadedImage {
    guard let loaded = preview(request) else { throw ImageLoadError.unavailable }
    return loaded
  }
}

@MainActor
private final class StubInlineSession: InlinePlaybackSession {
  let player: AVPlayer? = AVPlayer()
  var onEnd: (@MainActor @Sendable () -> Void)?
  var onFailure: (@MainActor @Sendable () -> Void)?
  var onControl: (@MainActor @Sendable (PlaybackControl) -> Void)?
  var position: Double? = 1.5
  private(set) var stopped = false

  func observeAccessLog(
    surface: PlaybackSurface, kind: PlaybackMediaKind,
    onSample: @escaping @MainActor @Sendable (VideoPlaybackAccessSample) -> Void
  ) {}

  func seek(to seconds: Double) async {}
  func update(_ plan: PlaybackPlan) {}

  func play() {
    onControl?(.playing)
  }

  func pause() {
    onControl?(.paused)
  }

  func stop() {
    stopped = true
  }
}

@MainActor
private func makeSolidCGImage(red: CGFloat, green: CGFloat, blue: CGFloat, size: CGSize) -> CGImage
{
  let format = UIGraphicsImageRendererFormat()
  format.scale = 1
  format.opaque = true
  let renderer = UIGraphicsImageRenderer(size: size, format: format)
  return renderer.image { ctx in
    UIColor(red: red, green: green, blue: blue, alpha: 1).setFill()
    ctx.fill(CGRect(origin: .zero, size: size))
  }.cgImage!
}

@MainActor
private func samplePixel(of view: UIView, at point: CGPoint) -> (r: UInt8, g: UInt8, b: UInt8) {
  let format = UIGraphicsImageRendererFormat()
  format.scale = 1
  format.opaque = true
  let renderer = UIGraphicsImageRenderer(bounds: view.bounds, format: format)
  let image = renderer.image { ctx in
    view.layer.render(in: ctx.cgContext)
  }
  guard let cg = image.cgImage else { return (0, 0, 0) }
  let x = max(0, min(cg.width - 1, Int(point.x.rounded())))
  let y = max(0, min(cg.height - 1, Int(point.y.rounded())))
  var rgba: [UInt8] = [0, 0, 0, 0]
  let colorSpace = CGColorSpaceCreateDeviceRGB()
  rgba.withUnsafeMutableBytes { buf in
    guard let base = buf.baseAddress,
      let ctx = unsafe CGContext(
        data: base, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return }
    ctx.draw(cg, in: CGRect(x: -x, y: -(cg.height - 1 - y), width: cg.width, height: cg.height))
  }
  return (rgba[0], rgba[1], rgba[2])
}

@Suite(.serialized)
@MainActor
struct InlineVideoPillarboxTests {
  private let owner = AccountRef(
    id: AccountID(userID: "video-pillarbox-reader"), sessionGeneration: 1)

  private func findNativeMediaTile(in view: UIView) -> NativeMediaTileView? {
    if let tile = view as? NativeMediaTileView { return tile }
    for subview in view.subviews {
      if let found = findNativeMediaTile(in: subview) { return found }
    }
    return nil
  }

  private func findAVPlayerLayerView(in view: UIView) -> UIView? {
    if view.layer is AVPlayerLayer { return view }
    for subview in view.subviews {
      if let found = findAVPlayerLayerView(in: subview) { return found }
    }
    return nil
  }

  private func makePortraitVideoFixture(query: QueryIdentity) -> (
    [TimelineEntry], EntityDelta, Media
  ) {
    let authorID = UserIdentity(userID: "author-vid")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Video Author")
    author.username = .value("vidauthor")
    let postID = PostIdentity(postID: "vid-post-1")
    let entryID = EntryIdentity(query: query, entryID: "entry-vid-1")
    let media = Media(
      id: .remote("portrait-vid-1"), kind: .video,
      previewURL: URL(string: "https://pbs.twimg.com/ext_tw_video_thumb/1/pu/img/poster.jpg"),
      alt: "Portrait video", width: 720, height: 1280, durationMilliseconds: 15_000,
      variants: [
        MediaVariant(
          url: URL(string: "https://video.twimg.com/ext_tw_video/1/pu/vid/720x1280/clip.mp4")!,
          contentType: "video/mp4", bitrate: 1_500_000)
      ])
    var patch = PostPatch(id: postID)
    patch.author = .value(authorID)
    patch.createdAt = .value(Date(timeIntervalSince1970: 1_700_000_000))
    patch.content = .value(
      .plain(
        TextDocument(rawText: "Bookmark portrait video", textRevision: "rev-1", indexUnit: .utf16)))
    patch.media = .value([media])
    var delta = EntityDelta()
    delta.users = [author]
    delta.posts = [patch]
    let entry = TimelineEntry(
      id: entryID, sortIndex: "200000", content: .item(.post(.present(postID), repost: nil)))
    return ([entry], delta, media)
  }

  @Test(.timeLimit(.minutes(1)))
  func nativePortraitVideoHidesPosterBehindPillarboxBarsWithoutCropping() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(
      account: owner.id, timeline: .bookmarks, child: "search", filter: "clip")
    let (entries, delta, media) = makePortraitVideoFixture(query: query)
    let redPoster = makeSolidCGImage(
      red: 1, green: 0, blue: 0, size: CGSize(width: 180, height: 320))
    let loader = SolidPosterImageLoader(image: redPoster)
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: VideoPillarboxSource(entries: entries, delta: delta))
    let model = TimelinePageModel()
    let persistence = try await PersistenceActor.open(inMemory: true)
    let prefs = PreferencesModel(store: PreferenceStore(persistence: persistence))
    await prefs.loadDevice()
    let pool = InlinePlaybackPool()
    let env = MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false)

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: query, account: owner, reader: reader, images: loader, environment: env,
          model: model, showsLoadedSearch: false)
      }
      .transformEnvironment(\.readingServices) {
        $0.preferences = prefs
        $0.inlinePlaybackPool = pool
      }
      .environment(
        \.timelineFilters,
        TimelineFilters(account: owner.id, revision: 1, rules: .empty, settled: true)
      )
      .environment(\.networkPath, NetworkPathState(generation: 1, isSatisfied: true))
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true)
      .environment(\.timelineOverlayPresented, false)
    )
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    try await waitForNativeFrame {
      guard let tile = findNativeMediaTile(in: window) else { return false }
      return tile.bounds.width > 150 && tile.bounds.height > 150
    }
    let tile = try #require(findNativeMediaTile(in: window))
    for _ in 0..<5 { try await nextNativeFrame() }

    // Wait for red poster to render in the left margin before first frame.
    let leftMargin = CGPoint(x: 16, y: tile.mediaContainerView.bounds.midY)
    let rightMargin = CGPoint(
      x: tile.mediaContainerView.bounds.maxX - 16, y: tile.mediaContainerView.bounds.midY)
    try await waitForNativeFrame {
      samplePixel(of: tile.mediaContainerView, at: leftMargin).r > 200
    }

    // Install a stub playback model on the tile and start playback before first frame arrives.
    var latestSession: StubInlineSession?
    let playback = InlinePlaybackModel(makeSession: { _ in
      let session = StubInlineSession()
      latestSession = session
      return session
    })
    tile.playbackTask?.cancel()
    tile.playbackTask = nil
    tile.playbackModel = playback
    let cfg = try #require(tile.config)
    await playback.start(
      media: media, owner: owner, images: loader, pool: pool, environment: env, manual: true,
      context: cfg.playbackContext)
    tile.syncPlaybackUIAndTask()

    // 1. Before first frame: playerView stays hidden and red poster remains visible.
    #expect(tile.playerView.isHidden)
    #expect(!tile.imageView.isHidden)
    let beforeLeft = samplePixel(of: tile.mediaContainerView, at: leftMargin)
    #expect(beforeLeft.r > 200 && beforeLeft.g < 40 && beforeLeft.b < 40)

    // 2. First frame ready: playerView appears, keeps .resizeAspect (no crop), and hides poster
    //    behind opaque black pillarbox bars on both sides.
    playback.readyForDisplay(true, generation: playback.generation)
    tile.syncPlaybackUIAndTask()
    #expect(!tile.playerView.isHidden)
    #expect(tile.imageView.isHidden)
    #expect(tile.playerView.playerLayer?.videoGravity == .resizeAspect)
    #expect(tile.playerView.backgroundColor == .black)
    #expect(tile.playerView.isOpaque)
    let playingLeft = samplePixel(of: tile.mediaContainerView, at: leftMargin)
    let playingRight = samplePixel(of: tile.mediaContainerView, at: rightMargin)
    #expect(playingLeft.r < 15 && playingLeft.g < 15 && playingLeft.b < 15)
    #expect(playingRight.r < 15 && playingRight.g < 15 && playingRight.b < 15)

    // 3. Paused: keeps playerView visible with clean black margins (no stale poster bleed).
    playback.pause()
    tile.syncPlaybackUIAndTask()
    #expect(!tile.playerView.isHidden)
    #expect(tile.imageView.isHidden)
    let pausedLeft = samplePixel(of: tile.mediaContainerView, at: leftMargin)
    #expect(pausedLeft.r < 15 && pausedLeft.g < 15 && pausedLeft.b < 15)

    // 4. Exit playback (stop): playerView hides and red poster returns cleanly.
    playback.stop()
    tile.syncPlaybackUIAndTask()
    #expect(tile.playerView.isHidden)
    #expect(!tile.imageView.isHidden)
    #expect(tile.playerView.playerLayer?.player == nil)
    let stoppedLeft = samplePixel(of: tile.mediaContainerView, at: leftMargin)
    #expect(stoppedLeft.r > 200)

    // 5. Failure fallback: playerView hides, failureBanner appears, and poster returns cleanly.
    await playback.start(
      media: media, owner: owner, images: loader, pool: pool, environment: env, manual: true,
      context: cfg.playbackContext)
    playback.readyForDisplay(true, generation: playback.generation)
    tile.syncPlaybackUIAndTask()
    #expect(!tile.playerView.isHidden)
    latestSession?.onFailure?()
    tile.syncPlaybackUIAndTask()
    #expect(tile.playerView.isHidden)
    #expect(!tile.imageView.isHidden)
    #expect(!tile.failureBanner.isHidden)
    let failedLeft = samplePixel(of: tile.mediaContainerView, at: leftMargin)
    #expect(failedLeft.r > 200)

    // 6. endDisplay and prepareForReuse: playerView detaches and hides cleanly.
    tile.endDisplay()
    #expect(tile.playerView.isHidden)
    #expect(!tile.imageView.isHidden)
    #expect(tile.playerView.playerLayer?.player == nil)
    tile.prepareForReuse()
    #expect(tile.playerView.isHidden)
    #expect(!tile.imageView.isHidden)
    #expect(tile.playbackModel == nil)
    #expect(tile.failureBanner.isHidden)
  }

  @Test(.timeLimit(.minutes(1)))
  func swiftUIInlinePlayerSurfaceUsesOpaqueBlackAndResizeAspect() async throws {
    let playback = InlinePlaybackModel()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: Color.red
        .frame(width: 240, height: 240)
        .overlay {
          InlinePlayerSurface(model: playback)
            .clipShape(RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius))
        }
    )
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    try await waitForNativeFrame {
      guard let playerView = findAVPlayerLayerView(in: window) else { return false }
      return playerView.bounds.width >= 200
    }
    let playerView = try #require(findAVPlayerLayerView(in: window))
    let layer = try #require(playerView.layer as? AVPlayerLayer)
    #expect(playerView.backgroundColor == .black)
    #expect(playerView.isOpaque)
    #expect(layer.videoGravity == .resizeAspect)
    #expect(layer.backgroundColor == UIColor.black.cgColor)
    let margin = samplePixel(of: playerView, at: CGPoint(x: 16, y: 120))
    #expect(margin.r < 15 && margin.g < 15 && margin.b < 15)
  }

  @Test func nativeInlinePlayerViewDefaultsToOpaqueBlackAndResizeAspect() {
    let view = NativeInlinePlayerView()
    #expect(view.backgroundColor == .black)
    #expect(view.isOpaque)
    #expect(view.playerLayer?.videoGravity == .resizeAspect)
    #expect(view.playerLayer?.backgroundColor == UIColor.black.cgColor)
  }
}
