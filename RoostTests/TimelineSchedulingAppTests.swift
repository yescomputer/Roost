import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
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
import UniformTypeIdentifiers

@testable import RoostUI

private actor SchedulingScriptedSource: TimelineDataSource {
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

private actor SchedulingRecordingImages: ImageLoading {
  enum Event: Sendable, Equatable {
    case started(TimelineImagePrefetchKey, NetworkPriority)
    case cancelled(TimelineImagePrefetchKey)
  }

  nonisolated let events = TestEvents<Event>()
  private(set) var recordedRequests: [ImageRequest] = []
  private var holdRequests: Bool
  private var pending:
    [UUID: (
      key: TimelineImagePrefetchKey, continuation: CheckedContinuation<LoadedImage, any Error>
    )] = [:]
  private let responseImage: LoadedImage?

  init(holdRequests: Bool = false, responseImage: LoadedImage? = nil) {
    self.holdRequests = holdRequests
    self.responseImage = responseImage
  }

  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }

  func load(_ request: ImageRequest) async throws -> LoadedImage {
    let key = TimelineImagePrefetchKey(request)
    recordedRequests.append(request)
    events.send(.started(key, request.priority))
    if holdRequests {
      let id = UUID()
      return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
            return
          }
          pending[id] = (key, continuation)
        }
      } onCancel: {
        Task { await self.cancel(id: id) }
      }
    }
    if let responseImage { return responseImage }
    throw ImageLoadError.unavailable
  }

  private func cancel(id: UUID) {
    guard let entry = pending.removeValue(forKey: id) else { return }
    events.send(.cancelled(entry.key))
    entry.continuation.resume(throwing: CancellationError())
  }

  func releaseAllWithSuccess(_ image: LoadedImage) {
    holdRequests = false
    let items = Array(pending.values)
    pending.removeAll()
    for item in items {
      item.continuation.resume(returning: image)
    }
  }

  func finishAll() {
    holdRequests = false
    let items = Array(pending.values)
    pending.removeAll()
    for item in items {
      item.continuation.resume(throwing: CancellationError())
    }
  }

  func requests(with priority: NetworkPriority) -> [ImageRequest] {
    recordedRequests.filter { $0.priority == priority }
  }
}

private actor CountingPNGTransport: HTTPTransport {
  private let pngData: Data
  private(set) var requestCount = 0
  private(set) var requestedURLs: [URL] = []

  init(pngData: Data) { self.pngData = pngData }

  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    try await send(request, maximumBytes: maximumBytes, priority: .normal)
  }

  func send(
    _ request: URLRequest, maximumBytes: Int, priority: NetworkPriority
  ) async throws -> NetworkResponse {
    requestCount += 1
    if let url = request.url { requestedURLs.append(url) }
    return NetworkResponse(
      url: request.url!, status: 200,
      headers: ["cache-control": "public, max-age=3600"], body: pngData)
  }
}

private actor NullByteCache: MediaByteCaching {
  func load(_ key: MediaByteKey, owner: AccountRef?) async throws -> MediaCachedBytes? { nil }
  func store(_ data: Data, for key: MediaByteKey, owner: AccountRef?, maxAge: TimeInterval?)
    async throws -> MediaCachedBytes
  {
    MediaCachedBytes(data: data, expiresAt: Date().addingTimeInterval(maxAge ?? 3600))
  }
  func remove(_ key: MediaByteKey, owner: AccountRef?) async throws {}
}

private struct PermissiveAccountAuth: ImageAuthorizing {
  func validate(_ access: ImageAccess, credential: CredentialRef?) async throws {}
  func request(url: URL, access: ImageAccess) async throws -> AuthorizedImageRequest {
    var req = URLRequest(url: url)
    req.httpMethod = "GET"
    let cred: CredentialRef?
    if case .account(let owner) = access {
      cred = CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1)
    } else {
      cred = nil
    }
    return AuthorizedImageRequest(request: req, credential: cred)
  }
}

@MainActor @Observable private final class OverlayHostState {
  var overlayPresented = false
  var pushedChild = false
  var account: AccountRef
  var query: QueryIdentity
  init(account: AccountRef, query: QueryIdentity) {
    self.account = account
    self.query = query
  }
}

private struct OverlayTimelineHostView: View {
  @Bindable var state: OverlayHostState
  let reader: TimelineReader
  let images: any ImageLoading
  let preferences: PreferencesModel
  let pool: InlinePlaybackPool
  let model: TimelinePageModel
  var probeSink: DebugProbeSink = DebugProbeSink()

  var body: some View {
    NavigationStack {
      TimelinePageView(
        query: state.query,
        account: state.account,
        reader: reader,
        images: images,
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
        model: model
      )
      .navigationDestination(isPresented: $state.pushedChild) {
        Text("Child destination")
      }
    }
    .transformEnvironment(\.readingServices) {
      $0.preferences = preferences
      $0.inlinePlaybackPool = pool
    }
    .transformEnvironment(\.readingDiagnostics) {
      $0.debugProbeSink = probeSink
    }
    .environment(\.scenePhase, .active)
    .environment(\.timelinePageVisible, true)
    .environment(\.timelineOverlayPresented, state.overlayPresented)
  }
}

@MainActor private final class TileBodyCounter {
  var counts: [Int: Int] = [:]
}

private struct CountingTilePreview: View {
  let index: Int
  let counter: TileBodyCounter
  var body: some View {
    let _ = { counter.counts[index, default: 0] += 1 }()
    Rectangle().fill(.secondary.opacity(0.2)).frame(height: 180)
  }
}

private struct ThreeInlineTilesHarness: View {
  let owner: AccountRef
  let mediaItems: [Media]
  let images: any ImageLoading
  let pool: InlinePlaybackPool
  let coordinator: TimelineInlinePlaybackCoordinator
  let preferences: PreferencesModel
  let counter: TileBodyCounter

  var body: some View {
    VStack(spacing: 16) {
      ForEach(Array(mediaItems.enumerated()), id: \.offset) { index, media in
        InlineMediaTile(
          media: media,
          owner: owner,
          images: images,
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          openGallery: {},
          preview: { CountingTilePreview(index: index, counter: counter) }
        )
        .frame(height: 180)
      }
    }
    .transformEnvironment(\.readingServices) {
      $0.preferences = preferences
      $0.inlinePlaybackPool = pool
    }
    .transformEnvironment(\.postContext) {
      $0.inlinePlaybackCoordinator = coordinator
    }
    .environment(\.inlinePlaybackEnabled, true)
    .environment(\.scenePhase, .active)
  }
}

@Suite(.serialized) @MainActor struct TimelineSchedulingAppTests {
  private enum WaitError: Error { case timedOut(String) }
  private func eventually(
    _ label: String, timeout: Duration = .seconds(5),
    _ condition: @escaping @MainActor () async throws -> Bool
  ) async throws {
    do {
      try await waitForNativeFrame(timeout: timeout, condition)
    } catch TestWaitFailure.timedOut {
      throw WaitError.timedOut(label)
    }
  }
  private let owner = AccountRef(id: AccountID(userID: "sched-reader"), sessionGeneration: 1)
  private let secondAccount = AccountRef(
    id: AccountID(userID: "sched-reader-2"), sessionGeneration: 1)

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

  private func findCollectionView(in view: UIView) -> UICollectionView? {
    if let cv = view as? UICollectionView, cv.accessibilityIdentifier == "timeline-page" {
      return cv
    }
    return view.subviews.lazy.compactMap(findCollectionView).first
  }

  private func findPlayerLayers(in layer: CALayer) -> [AVPlayerLayer] {
    var result: [AVPlayerLayer] = []
    if let playerLayer = layer as? AVPlayerLayer { result.append(playerLayer) }
    for sub in layer.sublayers ?? [] {
      result.append(contentsOf: findPlayerLayers(in: sub))
    }
    return result
  }

  private func makeTinyMP4File() throws -> URL {
    let encoded =
      "AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAAIZnJlZQAAA8dtZGF0AAACrQYF//+p3EXpvebZSLeWLNgg2SPu73gyNjQgLSBjb3JlIDE2NCByMzEwOCAzMWUxOWY5IC0gSC4yNjQvTVBFRy00IEFWQyBjb2RlYyAtIENvcHlsZWZ0IDIwMDMtMjAyMyAtIGh0dHA6Ly93d3cudmlkZW9sYW4ub3JnL3gyNjQuaHRtbCAtIG9wdGlvbnM6IGNhYmFjPTEgcmVmPTMgZGVibG9jaz0xOjA6MCBhbmFseXNlPTB4MzoweDExMyBtZT1oZXggc3VibWU9NyBwc3k9MSBwc3lfcmQ9MS4wMDowLjAwIG1peGVkX3JlZj0xIG1lX3JhbmdlPTE2IGNocm9tYV9tZT0xIHRyZWxsaXM9MSA4eDhkY3Q9MSBjcW09MCBkZWFkem9uZT0yMSwxMSBmYXN0X3Bza2lwPTEgY2hyb21hX3FwX29mZnNldD0tMiB0aHJlYWRzPTEgbG9va2FoZWFkX3RocmVhZHM9MSBzbGljZWRfdGhyZWFkcz0wIG5yPTAgZGVjaW1hdGU9MSBpbnRlcmxhY2VkPTAgYmx1cmF5X2NvbXBhdD0wIGNvbnN0cmFpbmVkX2ludHJhPTAgYmZyYW1lcz0zIGJfcHlyYW1pZD0yIGJfYWRhcHQ9MSBiX2JpYXM9MCBkaXJlY3Q9MSB3ZWlnaHRiPTEgb3Blbl9nb3A9MCB3ZWlnaHRwPTIga2V5aW50PTI1MCBrZXlpbnRfbWluPTQgc2NlbmVjdXQ9NDAgaW50cmFfcmVmcmVzaD0wIHJjX2xvb2thaGVhZD00MCByYz1jcmYgbWJ0cmVlPTEgY3JmPTIzLjAgcWNvbXA9MC42MCBxcG1pbj0wIHFwbWF4PTY5IHFwc3RlcD00IGlwX3JhdGlvPTEuNDAgYXE9MToxLjAwAIAAAAAgZYiEABL//ujJ/MspLmdQrkeXSKdpxzCPR0j/rkHZk/EAAAAJQZojbEEP/qqW3gIATGF2YzYxLjE5LjEwMQACMEAOAAAACEGeQXiCPwxZARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcAAAAIAZ5iakEPD0gBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcAAAaCbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAA+gAAQAAAQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAwAAAqB0cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAAA+gAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAEAAAAAgAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAPoAAAgAAABAAAAAAIYbWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAABAAAAAQABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAABw21pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAAYNzdGJsAAAAv3N0c2QAAAAAAAAAAQAAAK9hdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAEAAIABIAAAASAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAGP//AAAANWF2Y0MBZAAK/+EAGGdkAAqs2URbARAAAAMAEAAAAwCA8SJZYAEABmjr48siwP34+AAAAAAQcGFzcAAAAAEAAAABAAAAFGJ0cnQAAAAAAAAX0AAAF9AAAAAYc3R0cwAAAAAAAAABAAAABAAAEAAAAAAUc3RzcwAAAAAAAAABAAAAAQAAAChjdHRzAAAAAAAAAAMAAAABAAAgAAAAAAEAAEAAAAAAAgAAEAAAAAAoc3RzYwAAAAAAAAACAAAAAQAAAAIAAAABAAAAAgAAAAEAAAABAAAAJHN0c3oAAAAAAAAAAAAAAAQAAALVAAAADQAAAAwAAAAMAAAAHHN0Y28AAAAAAAAAAwAAADAAAAMnAAADXwAAAw10cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAACAAAAAAAAA+gAAAAAAAAAAAAAAAEBAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAPoAAAEAAABAAAAAAKFbWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAACsRAAAsERVxAAAAAAALWhkbHIAAAAAAAAAAHNvdW4AAAAAAAAAAAAAAABTb3VuZEhhbmRsZXIAAAACMG1pbmYAAAAQc21oZAAAAAAAAAAAAAAAJGRpbmYAAAAcZHJlZgAAAAAAAAABAAAADHVybCAAAAABAAAB9HN0YmwAAAB+c3RzZAAAAAAAAAABAAAAbm1wNGEAAAAAAAAAAQAAAAAAAAAAAAEAEAAAAACsRAAAAAAANmVzZHMAAAAAA4CAgCUAAgAEgICAF0AVAAAAAAENiAAABgQFgICABRIIVuUABoCAgAECAAAAFGJ0cnQAAAAAAAENiAAABgQAAAAgc3R0cwAAAAAAAAACAAAALAAABAAAAAABAAAARAAAADRzdHNjAAAAAAAAAAMAAAABAAAAAQAAAAEAAAACAAAACwAAAAEAAAADAAAAIQAAAAEAAADIc3RzegAAAAAAAAAAAAAALQAAABUAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAABxzdGNvAAAAAAAAAAMAAAMSAAADMwAAA2sAAAAac2dwZAEAAAByb2xsAAAAAgAAAAH//wAAABxzYmdwAAAAAHJvbGwAAAABAAAALQAAAAEAAABhdWR0YQAAAFltZXRhAAAAAAAAACFoZGxyAAAAAAAAAABtZGlyYXBwbAAAAAAAAAAAAAAAACxpbHN0AAAAJKl0b28AAAAcZGF0YQAAAAEAAAAATGF2ZjYxLjcuMTAz"
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(
      "sched-video-\(UUID()).mp4")
    try #require(Data(base64Encoded: encoded)).write(to: file, options: .atomic)
    return file
  }

  private func makeTinyPNGData() throws -> Data {
    let context = try #require(
      unsafe CGContext(
        data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 0.0, green: 0.2, blue: 0.9, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    let cgImage = try #require(context.makeImage())
    let data = NSMutableData()
    let dest = try #require(
      CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(dest, cgImage, nil)
    #expect(CGImageDestinationFinalize(dest))
    return data as Data
  }

  private func makeLoadedBlueImage() throws -> LoadedImage {
    let context = try #require(
      unsafe CGContext(
        data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    return LoadedImage(
      decoded: try DecodedImage(
        image: #require(context.makeImage()), sourceWidth: 4, sourceHeight: 4,
        requestedMaximumDimension: 4),
      candidate: ImageCandidate(
        url: URL(string: "https://pbs.twimg.com/media/blue.jpg")!, quality: .small),
      source: .network)
  }

  private func makePreferences(autoplay: MediaAutoplay = .always) async throws -> PreferencesModel {
    let prefs = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await prefs.loadDevice()
    prefs.set(.mediaAutoplay, value: autoplay.rawValue)
    await prefs.flush()
    return prefs
  }

  private func makeVideoBatch(
    query: QueryIdentity,
    videoCount: Int,
    kind: MediaKind = .video,
    spacerBefore: Int = 0,
    spacerBetween: Int = 0,
    spacerAfter: Int = 0
  ) -> ([TimelineEntry], EntityDelta) {
    var entries: [TimelineEntry] = []
    var posts: [PostPatch] = []
    let authorID = UserIdentity(userID: "video-author")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Video Author")
    author.username = .value("video_author")

    var sort = 200_000
    func appendText(_ id: String, _ text: String) {
      let postID = PostIdentity(postID: id)
      var patch = PostPatch(id: postID)
      patch.author = .value(authorID)
      patch.content = .value(
        .plain(TextDocument(rawText: text, textRevision: "rev-\(id)", indexUnit: .utf16)))
      posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "entry-\(id)"),
          sortIndex: String(sort),
          content: .item(.post(.present(postID), repost: nil))))
      sort -= 10
    }

    for i in 0..<spacerBefore {
      appendText("before-\(i)", String(repeating: "Spacer before line \(i). ", count: 5))
    }

    for i in 0..<videoCount {
      let id = "vid-\(i)"
      let postID = PostIdentity(postID: id)
      var patch = PostPatch(id: postID)
      patch.author = .value(authorID)
      patch.content = .value(
        .plain(
          TextDocument(rawText: "Video post #\(i)", textRevision: "rev-\(id)", indexUnit: .utf16)))
      patch.media = .value([
        Media(
          id: .remote("media-vid-\(i)"),
          kind: kind,
          previewURL: nil,
          alt: "Video \(i)",
          width: 320,
          height: 200,
          durationMilliseconds: 2000,
          variants: [
            MediaVariant(
              url: URL(string: "https://video.twimg.com/sched-vid-\(i).mp4")!,
              contentType: "video/mp4", bitrate: nil)
          ])
      ])
      posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "entry-\(id)"),
          sortIndex: String(sort),
          content: .item(.post(.present(postID), repost: nil))))
      sort -= 10

      if i < videoCount - 1 {
        for j in 0..<spacerBetween {
          appendText("between-\(i)-\(j)", String(repeating: "Spacer between \(i)-\(j). ", count: 6))
        }
      }
    }

    for i in 0..<spacerAfter {
      appendText("after-\(i)", String(repeating: "Spacer after line \(i). ", count: 6))
    }

    var delta = EntityDelta()
    delta.users = [author]
    delta.posts = posts
    return (entries, delta)
  }

  // MARK: - A1. Center-Most Selection Switches and Releases Top Player

  @Test(.timeLimit(.minutes(1)))
  func scrollingToLowerCenteredVideoSwitchesPlaybackAndReleasesUpperPlayer() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let clipURL = try makeTinyMP4File()
    defer { try? FileManager.default.removeItem(at: clipURL) }

    let query = QueryIdentity(account: owner.id, timeline: .home)
    // Put 2 spacers above video 0 and 6 spacers between video 0 and video 1 so video 0 starts
    // centered in the viewport while video 1 is offscreen below.
    let (entries, delta) = makeVideoBatch(
      query: query, videoCount: 2, spacerBefore: 2, spacerBetween: 6, spacerAfter: 8)
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: SchedulingScriptedSource([(entries, delta)]))
    let preferences = try await makePreferences(autoplay: .always)
    let pool = InlinePlaybackPool()
    #if DEBUG
      pool.debugProbeSink = DebugProbeSink(playbackURL: { _ in clipURL })
    #endif
    let model = TimelinePageModel()
    let state = OverlayHostState(account: owner, query: query)

    let (window, host, prevKey) = try mountWindow(
      OverlayTimelineHostView(
        state: state, reader: reader, images: SchedulingRecordingImages(),
        preferences: preferences, pool: pool, model: model))
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      prevKey?.makeKey()
    }

    // Video 0 (item 2) starts playing initially.
    let video0IP = IndexPath(item: 2, section: 0)
    try await eventually("initial video 0 playing") {
      host.view.layoutIfNeeded()
      guard let cv = self.findCollectionView(in: host.view),
        let cell0 = cv.cellForItem(at: video0IP)
      else { return false }
      return pool.selected != nil
        && self.findPlayerLayers(in: cell0.layer).contains { $0.player != nil }
    }
    let cv = try #require(findCollectionView(in: host.view))
    let firstSelected = try #require(pool.selected)

    // Scroll so the second video (item 9) sits squarely in the center of the viewport.
    let controller = try #require(cv.delegate as? TimelineCollectionViewController)
    let targetIP = IndexPath(item: 9, section: 0)
    let targetID = try #require(controller.dataSource.itemIdentifier(for: targetIP))
    controller.performSynchronousFarRestore(
      anchor: TimelineVisualAnchor(itemID: targetID, intraRowOffset: 0), overrideUser: true)
    cv.layoutIfNeeded()
    if let attrs = cv.layoutAttributesForItem(at: targetIP) {
      let visibleHeight =
        cv.bounds.height - cv.adjustedContentInset.top - cv.adjustedContentInset.bottom
      let targetTop = max(0, attrs.frame.midY - visibleHeight / 2)
      cv.setContentOffset(
        CGPoint(x: 0, y: targetTop - cv.adjustedContentInset.top), animated: false)
      cv.layoutIfNeeded()
    }
    controller.inlinePlaybackCoordinator.didSettleScroll()

    var switchDiag = ""
    do {
      try await waitForNativeFrame(timeout: .seconds(5)) {
        host.view.layoutIfNeeded()
        let visIPs = cv.indexPathsForVisibleItems.sorted().map(\.item)
        let cellTarget = cv.cellForItem(at: targetIP)
        let targetPlayers = cellTarget.map { self.findPlayerLayers(in: $0.layer) } ?? []
        let targetPlaying = targetPlayers.contains { $0.player != nil }
        let cell0Players =
          cv.cellForItem(at: video0IP).map {
            self.findPlayerLayers(in: $0.layer).filter { $0.player != nil }.count
          } ?? 0
        switchDiag =
          "vis=\(visIPs) hasTarget=\(cellTarget != nil) targetLayers=\(targetPlayers.count) targetPlaying=\(targetPlaying) cell0Players=\(cell0Players) firstSel=\(firstSelected) curSel=\(String(describing: pool.selected)) coordSel=\(String(describing: controller.inlinePlaybackCoordinator.activeSelectedID))"
        return pool.selected != nil && pool.selected != firstSelected && targetPlaying
          && cell0Players == 0
      }
    } catch {
      throw WaitError.timedOut("lower video 9: \(switchDiag)")
    }

    // Only one active inline player exists in the entire collection view.
    let activeLayers = findPlayerLayers(in: cv.layer).filter { $0.player != nil }
    #expect(activeLayers.count == 1)
  }

  // MARK: - A2. Fast Programmatic Scroll Defers Creation Until Settled

  @Test(.timeLimit(.minutes(1)))
  func fastProgrammaticScrollCreatesNoIntermediatePlayersAndStartsCenteredVideoAfterSettling()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let clipURL = try makeTinyMP4File()
    defer { try? FileManager.default.removeItem(at: clipURL) }

    let query = QueryIdentity(account: owner.id, timeline: .home)
    let (entries, delta) = makeVideoBatch(
      query: query, videoCount: 10, spacerBefore: 0, spacerBetween: 0, spacerAfter: 4)
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: SchedulingScriptedSource([(entries, delta)]))
    let preferences = try await makePreferences(autoplay: .always)
    let pool = InlinePlaybackPool()
    var createdURLs: [URL] = []
    #if DEBUG
      pool.debugProbeSink = DebugProbeSink(playbackURL: { url in
        createdURLs.append(url)
        return clipURL
      })
    #endif
    let model = TimelinePageModel()
    let state = OverlayHostState(account: owner, query: query)

    let (window, host, prevKey) = try mountWindow(
      OverlayTimelineHostView(
        state: state, reader: reader, images: SchedulingRecordingImages(),
        preferences: preferences, pool: pool, model: model))
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      prevKey?.makeKey()
    }

    // Wait for initial settled load.
    var diag = ""
    do {
      try await waitForNativeFrame(timeout: .seconds(5)) {
        host.view.layoutIfNeeded()
        guard let cv = self.findCollectionView(in: host.view) else {
          diag = "no-cv"
          return false
        }
        let allLayers = self.findPlayerLayers(in: cv.layer)
        let nonNilPlayers = allLayers.filter { $0.player != nil }.count
        diag =
          "rows=\(model.rows.count) contentH=\(cv.contentSize.height) boundsH=\(cv.bounds.height) selected=\(String(describing: pool.selected)) created=\(createdURLs.count) layers=\(allLayers.count) activePlayers=\(nonNilPlayers)"
        return model.rows.count == 14 && cv.contentSize.height > cv.bounds.height
          && pool.selected != nil && !createdURLs.isEmpty
      }
    } catch {
      throw WaitError.timedOut("fast scroll initial: \(diag)")
    }
    let cv = try #require(findCollectionView(in: host.view))
    let beforeFastScrollCount = createdURLs.count

    // Rapidly scroll across all intermediate videos in fast steps (~200 pt per frame >> 600 pt/s).
    let maxOffsetY = max(
      0, cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
    let startY = cv.contentOffset.y
    let steps = 12
    for step in 1...steps {
      let progress = CGFloat(step) / CGFloat(steps)
      let y = startY + (maxOffsetY * 0.72) * progress
      cv.setContentOffset(CGPoint(x: 0, y: y), animated: false)
      cv.layoutIfNeeded()
      try await nextNativeFrame()
    }

    // During fast scrolling, ZERO new players may be created for passing videos.
    #expect(
      createdURLs.count == beforeFastScrollCount,
      "fast scroll created unexpected intermediate players: \(createdURLs.dropFirst(beforeFastScrollCount))"
    )

    // After stopping, the unified settle dwell expires and starts ONLY the centered video.
    try await eventually("fast scroll post-settle video started", timeout: .seconds(3)) {
      host.view.layoutIfNeeded()
      return createdURLs.count == beforeFastScrollCount + 1 && pool.selected != nil
        && self.findPlayerLayers(in: cv.layer).filter { $0.player != nil }.count == 1
    }
    #expect(createdURLs.count == beforeFastScrollCount + 1)
  }

  // MARK: - A3. Temporary Overlay Suspends & Resumes Same Session

  @Test(.timeLimit(.minutes(1)))
  func drawerOrSheetOverlaySuspendsPlayerAndResumesSameSessionWhenClosed() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let clipURL = try makeTinyMP4File()
    defer { try? FileManager.default.removeItem(at: clipURL) }

    let query = QueryIdentity(account: owner.id, timeline: .home)
    // Use animatedGIF so AVPlayerLooper loops the 1-second fixture cleanly while testing
    // suspend/resume of the exact same live AVPlayer across overlay presentation.
    let (entries, delta) = makeVideoBatch(
      query: query, videoCount: 1, kind: .animatedGIF, spacerAfter: 4)
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: SchedulingScriptedSource([(entries, delta)]))
    let preferences = try await makePreferences(autoplay: .always)
    let pool = InlinePlaybackPool()
    var createdSessions = 0
    #if DEBUG
      pool.debugProbeSink = DebugProbeSink(playbackURL: { _ in
        createdSessions += 1
        return clipURL
      })
    #endif
    let model = TimelinePageModel()
    let state = OverlayHostState(account: owner, query: query)

    let (window, host, prevKey) = try mountWindow(
      OverlayTimelineHostView(
        state: state, reader: reader, images: SchedulingRecordingImages(),
        preferences: preferences, pool: pool, model: model))
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      prevKey?.makeKey()
    }

    try await eventually("overlay test initial player running") {
      host.view.layoutIfNeeded()
      guard let cv = self.findCollectionView(in: host.view),
        let player = self.findPlayerLayers(in: cv.layer).compactMap(\.player).first
      else { return false }
      return player.rate > 0
    }
    let cv = try #require(findCollectionView(in: host.view))
    let originalPlayer = try #require(findPlayerLayers(in: cv.layer).compactMap(\.player).first)
    #expect(createdSessions == 1)

    // Present drawer/sheet overlay: player pauses while keeping the exact same live session.
    state.overlayPresented = true
    var overlayDiag = ""
    do {
      try await waitForNativeFrame(timeout: .seconds(3)) {
        host.view.layoutIfNeeded()
        let current = self.findPlayerLayers(in: cv.layer).compactMap(\.player).first
        overlayDiag =
          "origRate=\(originalPlayer.rate) origItem=\(originalPlayer.currentItem != nil) curSame=\(current === originalPlayer) poolSelected=\(String(describing: pool.selected))"
        return originalPlayer.rate == 0 && originalPlayer.currentItem != nil
      }
    } catch {
      throw WaitError.timedOut("overlay pause: \(overlayDiag)")
    }
    #expect(findPlayerLayers(in: cv.layer).compactMap(\.player).first === originalPlayer)

    // Dismiss overlay: the exact same AVPlayer resumes without creating a new session.
    state.overlayPresented = false
    try await eventually("overlay dismissed player resumed", timeout: .seconds(3)) {
      host.view.layoutIfNeeded()
      return originalPlayer.rate > 0
    }
    #expect(findPlayerLayers(in: cv.layer).compactMap(\.player).first === originalPlayer)
    #expect(createdSessions == 1)
  }

  @Test(.timeLimit(.minutes(1)))
  func navigationPushStopsPlaybackAndPoppingBackResumesAutoplaySelection() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let clipURL = try makeTinyMP4File()
    defer { try? FileManager.default.removeItem(at: clipURL) }

    let query = QueryIdentity(account: owner.id, timeline: .home)
    let (entries, delta) = makeVideoBatch(
      query: query, videoCount: 1, kind: .animatedGIF, spacerAfter: 4)
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: SchedulingScriptedSource([(entries, delta)]))
    let preferences = try await makePreferences(autoplay: .always)
    let pool = InlinePlaybackPool()
    #if DEBUG
      pool.debugProbeSink = DebugProbeSink(playbackURL: { _ in clipURL })
    #endif
    let model = TimelinePageModel()
    let state = OverlayHostState(account: owner, query: query)

    let (window, host, prevKey) = try mountWindow(
      OverlayTimelineHostView(
        state: state, reader: reader, images: SchedulingRecordingImages(),
        preferences: preferences, pool: pool, model: model))
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      prevKey?.makeKey()
    }

    try await eventually("initial autoplay before navigation push") {
      host.view.layoutIfNeeded()
      guard let cv = self.findCollectionView(in: host.view),
        let player = self.findPlayerLayers(in: cv.layer).compactMap(\.player).first
      else { return false }
      return pool.selected != nil && player.rate > 0
    }

    // Push a child screen onto the NavigationStack: triggers `.onDisappear` + `viewDidDisappear`.
    state.pushedChild = true
    try await eventually("navigation push stops inline player", timeout: .seconds(5)) {
      host.view.layoutIfNeeded()
      return pool.selected == nil
    }

    // Pop back to the timeline: tile must remain registered and automatically resume playback.
    state.pushedChild = false
    try await eventually("navigation pop resumes autoplay", timeout: .seconds(5)) {
      host.view.layoutIfNeeded()
      guard let cv = self.findCollectionView(in: host.view),
        let player = self.findPlayerLayers(in: cv.layer).compactMap(\.player).first
      else { return false }
      return pool.selected != nil && player.rate > 0
    }
  }

  // MARK: - A4. Switching Selected Video Does Not Re-Evaluate Sibling Tiles or Rows

  @Test(.timeLimit(.minutes(1)))
  func switchingSelectedTileDoesNotReevaluateSiblingTilesOrPostContent() async throws {
    let clipURL = try makeTinyMP4File()
    defer { try? FileManager.default.removeItem(at: clipURL) }

    let preferences = try await makePreferences(autoplay: .always)
    let pool = InlinePlaybackPool()
    #if DEBUG
      pool.debugProbeSink = DebugProbeSink(playbackURL: { _ in clipURL })
    #endif
    let coordinator = TimelineInlinePlaybackCoordinator()
    coordinator.pool = pool
    let counter = TileBodyCounter()
    let mediaItems = (0..<3).map { idx in
      Media(
        id: .remote("sib-\(idx)"), kind: .video, previewURL: nil, alt: "Sibling \(idx)",
        width: 320, height: 180, durationMilliseconds: 2000,
        variants: [
          MediaVariant(
            url: URL(string: "https://video.twimg.com/sib-\(idx).mp4")!,
            contentType: "video/mp4", bitrate: nil)
        ])
    }

    let (window, host, prevKey) = try mountWindow(
      ThreeInlineTilesHarness(
        owner: owner, mediaItems: mediaItems, images: SchedulingRecordingImages(),
        pool: pool, coordinator: coordinator, preferences: preferences, counter: counter))
    defer {
      coordinator.stopAll()
      window.isHidden = true
      window.rootViewController = nil
      prevKey?.makeKey()
    }

    // Verify directly with 3 mounted InlineMediaTiles sharing the same InlinePlaybackPool that
    // switching pool.selected does not re-evaluate sibling tiles.
    for _ in 0..<5 { try await nextNativeFrame() }
    let siblingBaseline = counter.counts[2, default: 0]
    #expect(siblingBaseline >= 1)

    // Verify with a real 3-video TimelinePageView that switching selection triggers ZERO
    // TimelinePostView.postContent or HostedCell re-evaluations, and sibling tile 2 in the
    // 3-tile harness also remains untouched when pool.selected switches.
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let (entries, delta) = makeVideoBatch(query: query, videoCount: 3, spacerAfter: 4)
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: SchedulingScriptedSource([(entries, delta)]))
    let model = TimelinePageModel()
    let state = OverlayHostState(account: owner, query: query)
    var postContentPasses = 0
    var hostedCellPasses = 0
    let probeSink = DebugProbeSink(viewStackDepth: { surface, _ in
      if surface == "TimelinePostView.postContent" { postContentPasses += 1 }
      if surface == "TimelinePageView.HostedCell" { hostedCellPasses += 1 }
    })

    let (window2, host2, prevKey2) = try mountWindow(
      OverlayTimelineHostView(
        state: state, reader: reader, images: SchedulingRecordingImages(),
        preferences: preferences, pool: pool, model: model, probeSink: probeSink))
    defer {
      model.stop()
      window2.isHidden = true
      window2.rootViewController = nil
      prevKey2?.makeKey()
    }

    try await waitForNativeFrame(timeout: .seconds(5)) {
      host2.view.layoutIfNeeded()
      guard let cv = self.findCollectionView(in: host2.view) else { return false }
      return pool.selected != nil && cv.visibleCells.count >= 2
    }
    for _ in 0..<5 { try await nextNativeFrame() }
    // Scroll slightly off top first so `atTop` is already false and visible rows are settled,
    // then record baseline post/cell evaluations while switching selection via manual tap on an
    // already-visible video tile (so no new offscreen cells dequeue).
    let cv = try #require(findCollectionView(in: host2.view))
    let controller = try #require(cv.delegate as? TimelineCollectionViewController)
    cv.setContentOffset(CGPoint(x: 0, y: 20 - cv.adjustedContentInset.top), animated: false)
    cv.layoutIfNeeded()
    controller.inlinePlaybackCoordinator.didSettleScroll()
    for _ in 0..<5 { try await nextNativeFrame() }

    let initialSelected = try #require(pool.selected)
    let baselinePostPasses = postContentPasses
    let baselineCellPasses = hostedCellPasses
    let siblingCountBeforeSwitch = counter.counts[2, default: 0]

    // Switch selection to another already-visible video tile (video 0) by tapping its Play control
    // so no new cells dequeue and `atTop` does not change.
    let cell0 = try #require(cv.cellForItem(at: IndexPath(item: 0, section: 0)))
    let playButton0 = try #require(findButton(in: cell0, identifier: "inline-media-play"))
    playButton0.sendActions(for: .touchUpInside)

    try await eventually("sibling test switched selected video", timeout: .seconds(3)) {
      host2.view.layoutIfNeeded()
      return pool.selected != nil && pool.selected != initialSelected
    }
    for _ in 0..<5 { try await nextNativeFrame() }

    // Switching selected video must NOT re-evaluate sibling InlineMediaTiles, TimelinePostView
    // postContent bodies, or hosted collection cells.
    #expect(counter.counts[2, default: 0] == siblingCountBeforeSwitch)
    #expect(postContentPasses == baselinePostPasses)
    #expect(hostedCellPasses == baselineCellPasses)
    _ = host
  }

  private func findButton(in view: UIView, identifier: String) -> UIButton? {
    if let button = view as? UIButton, button.accessibilityIdentifier == identifier {
      return button
    }
    for sub in view.subviews {
      if let found = findButton(in: sub, identifier: identifier) { return found }
    }
    return nil
  }

  // MARK: - A5. Carousel Video Only Becomes Candidate When Active Item

  @Test(.timeLimit(.minutes(1)))
  func carouselVideoBecomesAutoplayCandidateOnlyWhenSelectedInCarousel() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let clipURL = try makeTinyMP4File()
    defer { try? FileManager.default.removeItem(at: clipURL) }

    let query = QueryIdentity(account: owner.id, timeline: .home)
    let authorID = UserIdentity(userID: "carousel-author")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Carousel Author")
    author.username = .value("carousel_author")

    let postID = PostIdentity(postID: "carousel-post")
    let photoMedia = Media(
      id: .remote("carousel-photo"), kind: .image,
      previewURL: URL(string: "https://pbs.twimg.com/media/carousel-photo.jpg"),
      alt: "Photo", width: 800, height: 600, durationMilliseconds: nil, variants: [])
    let videoMedia = Media(
      id: .remote("carousel-video"), kind: .video,
      previewURL: nil, alt: "Carousel video", width: 800, height: 600,
      durationMilliseconds: 2000,
      variants: [
        MediaVariant(
          url: URL(string: "https://video.twimg.com/carousel-video.mp4")!,
          contentType: "video/mp4", bitrate: nil)
      ])
    var patch = PostPatch(id: postID)
    patch.author = .value(authorID)
    patch.content = .value(
      .plain(
        TextDocument(
          rawText: "Mixed carousel post", textRevision: "rev-carousel", indexUnit: .utf16)))
    patch.media = .value([photoMedia, videoMedia])
    let entryID = EntryIdentity(query: query, entryID: "entry-carousel")
    let entries = [
      TimelineEntry(
        id: entryID, sortIndex: "100", content: .item(.post(.present(postID), repost: nil)))
    ]
    var delta = EntityDelta()
    delta.users = [author]
    delta.posts = [patch]

    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: SchedulingScriptedSource([(entries, delta)]))
    let preferences = try await makePreferences(autoplay: .always)
    let pool = InlinePlaybackPool()
    #if DEBUG
      pool.debugProbeSink = DebugProbeSink(playbackURL: { _ in clipURL })
    #endif
    let model = TimelinePageModel()
    let state = OverlayHostState(account: owner, query: query)

    let (window, host, prevKey) = try mountWindow(
      OverlayTimelineHostView(
        state: state, reader: reader, images: SchedulingRecordingImages(),
        preferences: preferences, pool: pool, model: model))
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      prevKey?.makeKey()
    }

    try await waitForNativeFrame(timeout: .seconds(5)) {
      host.view.layoutIfNeeded()
      guard let cv = self.findCollectionView(in: host.view) else { return false }
      return model.rows.count == 1 && cv.cellForItem(at: IndexPath(item: 0, section: 0)) != nil
    }
    for _ in 0..<8 { try await nextNativeFrame() }
    let cv = try #require(findCollectionView(in: host.view))

    // Resting on item 0 (photo): video at index 1 must NOT be selected or create a player.
    #expect(pool.selected == nil)
    #expect(findPlayerLayers(in: cv.layer).allSatisfy { $0.player == nil })

    // Switch carousel to item 1 (video): video becomes current and starts playing.
    let childID = try #require(model.rows.first?.children.first?.id)
    let key = TimelineRowStateKey.entry(entryID, child: childID, placement: .post(postID))
    model.rowState.setSelectedMedia(videoMedia.id, for: key)

    try await eventually("carousel video selected and playing", timeout: .seconds(5)) {
      host.view.layoutIfNeeded()
      return pool.selected != nil
        && self.findPlayerLayers(in: cv.layer).contains { $0.player != nil }
    }

    // Switch carousel back to item 0 (photo): video stops and releases its player immediately.
    model.rowState.setSelectedMedia(photoMedia.id, for: key)
    try await eventually("carousel video stopped when switched back to photo", timeout: .seconds(3))
    {
      host.view.layoutIfNeeded()
      return pool.selected == nil
        && self.findPlayerLayers(in: cv.layer).allSatisfy { $0.player == nil }
    }
  }

  // MARK: - B1. Prefetch Request Identity Parity & Zero Refetch on Prefetched Row

  @Test(.timeLimit(.minutes(1)))
  func prefetchRequestsMatchDisplayedRowIdentitiesAndPrefetchedRowDisplaysWithoutRefetch()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let query = QueryIdentity(account: owner.id, timeline: .home)
    let avatarURL = try #require(URL(string: "https://pbs.twimg.com/profile_images/9/av.jpg"))
    let photoURL = try #require(URL(string: "https://pbs.twimg.com/media/rich-photo.jpg"))
    let quoteAvatarURL = try #require(URL(string: "https://pbs.twimg.com/profile_images/9/qav.jpg"))
    let quoteMediaURL = try #require(URL(string: "https://pbs.twimg.com/media/rich-quote.jpg"))

    let authorID = UserIdentity(userID: "rich-author")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Rich Author")
    author.username = .value("rich_author")
    author.avatarURL = .value(avatarURL)

    let quotedAuthorID = UserIdentity(userID: "quoted-author")
    var quotedAuthor = UserPatch(id: quotedAuthorID, fetchedAt: Date())
    quotedAuthor.name = .value("Quoted Author")
    quotedAuthor.username = .value("quoted_author")
    quotedAuthor.avatarURL = .value(quoteAvatarURL)

    var entries: [TimelineEntry] = []
    var posts: [PostPatch] = []
    var sort = 200_000
    // 14 tall text filler posts so item 14 starts well offscreen.
    for i in 0..<14 {
      let id = PostIdentity(postID: "filler-\(i)")
      var patch = PostPatch(id: id)
      patch.author = .value(UserIdentity(userID: "plain-\(i)"))
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: String(repeating: "Filler text row \(i) pushing target offscreen. ", count: 6),
            textRevision: "rev-f-\(i)", indexUnit: .utf16)))
      posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "entry-filler-\(i)"),
          sortIndex: String(sort),
          content: .item(.post(.present(id), repost: nil))))
      sort -= 10
    }

    let quotedPostID = PostIdentity(postID: "rich-quoted")
    var quotedPatch = PostPatch(id: quotedPostID)
    quotedPatch.author = .value(quotedAuthorID)
    quotedPatch.content = .value(
      .plain(
        TextDocument(
          rawText: "Quoted text with thumbnail", textRevision: "rev-rq", indexUnit: .utf16)))
    quotedPatch.media = .value([
      Media(
        id: .remote("rq-media"), kind: .image, previewURL: quoteMediaURL, alt: nil,
        width: 1600, height: 900, durationMilliseconds: nil, variants: [])
    ])
    posts.append(quotedPatch)

    let targetPostID = PostIdentity(postID: "rich-target")
    var targetPatch = PostPatch(id: targetPostID)
    targetPatch.author = .value(authorID)
    targetPatch.content = .value(
      .plain(TextDocument(rawText: "Rich media post", textRevision: "rev-rt", indexUnit: .utf16)))
    targetPatch.media = .value([
      Media(
        id: .remote("rt-media"), kind: .image, previewURL: photoURL, alt: nil,
        width: 1200, height: 800, durationMilliseconds: nil, variants: [])
    ])
    targetPatch.quote = .value(.present(quotedPostID))
    posts.append(targetPatch)
    entries.append(
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "entry-rich-target"),
        sortIndex: String(sort),
        content: .item(.post(.present(targetPostID), repost: nil))))

    var delta = EntityDelta()
    delta.users = [author, quotedAuthor]
    delta.posts = posts

    // --- Part 1: Verify exact request identity parity ---
    let recorder = SchedulingRecordingImages()
    let reader1 = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root.appendingPathComponent("1")),
      source: SchedulingScriptedSource([(entries, delta)]))
    let preferences = try await makePreferences(autoplay: .never)
    let pool = InlinePlaybackPool()
    let model1 = TimelinePageModel()
    let state1 = OverlayHostState(account: owner, query: query)

    let (window1, host1, prevKey1) = try mountWindow(
      OverlayTimelineHostView(
        state: state1, reader: reader1, images: recorder,
        preferences: preferences, pool: pool, model: model1))
    defer {
      model1.stop()
      window1.isHidden = true
      window1.rootViewController = nil
      prevKey1?.makeKey()
    }

    try await waitForNativeFrame(timeout: .seconds(5)) {
      host1.view.layoutIfNeeded()
      guard let cv = self.findCollectionView(in: host1.view) else { return false }
      return model1.rows.count == 15 && cv.numberOfItems(inSection: 0) == 15
    }
    let cv1 = try #require(findCollectionView(in: host1.view))
    let controller1 = try #require(cv1.delegate as? TimelineCollectionViewController)
    let targetIP = IndexPath(item: 14, section: 0)
    #expect(cv1.cellForItem(at: targetIP) == nil)

    // Invoke UIKit prefetch callback directly for the offscreen rich row.
    controller1.collectionView(cv1, prefetchItemsAt: [targetIP])
    try await eventually("prefetch captured 4 background requests", timeout: .seconds(3)) {
      await recorder.requests(with: .background).count >= 4
    }
    let prefetchedKeys = Set(
      await recorder.requests(with: .background).map(TimelineImagePrefetchKey.init))
    #expect(prefetchedKeys.count == 4)

    // Scroll target row into view via far restore and capture interactive requests issued by RemoteImage.
    let targetItemID1 = try #require(controller1.dataSource.itemIdentifier(for: targetIP))
    controller1.performSynchronousFarRestore(
      anchor: TimelineVisualAnchor(itemID: targetItemID1, intraRowOffset: 0), overrideUser: true)
    cv1.layoutIfNeeded()
    try await eventually("visible row issued 4 interactive requests", timeout: .seconds(3)) {
      host1.view.layoutIfNeeded()
      return await recorder.requests(with: .interactive).count >= 4
    }
    let displayedKeys = Set(
      await recorder.requests(with: .interactive).map(TimelineImagePrefetchKey.init))
    #expect(displayedKeys == prefetchedKeys)

    // --- Part 2: Real ImageLoader serves prefetched row from memory with ZERO new HTTP fetches ---
    let png = try makeTinyPNGData()
    let transport = CountingPNGTransport(pngData: png)
    let realLoader = try ImageLoader(
      transport: transport, cache: NullByteCache(), authorization: PermissiveAccountAuth())
    let reader2 = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root.appendingPathComponent("2")),
      source: SchedulingScriptedSource([(entries, delta)]))
    let model2 = TimelinePageModel()
    let state2 = OverlayHostState(account: owner, query: query)

    let (window2, host2, prevKey2) = try mountWindow(
      OverlayTimelineHostView(
        state: state2, reader: reader2, images: realLoader,
        preferences: preferences, pool: pool, model: model2))
    defer {
      model2.stop()
      window2.isHidden = true
      window2.rootViewController = nil
      prevKey2?.makeKey()
    }

    try await waitForNativeFrame(timeout: .seconds(5)) {
      host2.view.layoutIfNeeded()
      guard let cv = self.findCollectionView(in: host2.view) else { return false }
      return model2.rows.count == 15 && cv.numberOfItems(inSection: 0) == 15
    }
    let cv2 = try #require(findCollectionView(in: host2.view))
    let controller2 = try #require(cv2.delegate as? TimelineCollectionViewController)

    controller2.collectionView(cv2, prefetchItemsAt: [targetIP])
    try await waitForNativeFrame(timeout: .seconds(5)) {
      await transport.requestCount == 4 && controller2.imagePrefetcher.activeTaskCount == 0
    }
    let countAfterPrefetch = await transport.requestCount
    #expect(countAfterPrefetch == 4)
    // Verify the decoded images are already in memory cache before scrolling on screen so
    // RemoteImage renders immediately without a placeholder flash.
    let expectedVisibleRequests = controller2.prefetchImageRequests(
      for: try #require(controller2.dataSource.itemIdentifier(for: targetIP)),
      input: try #require(controller2.currentInput))
    #expect(expectedVisibleRequests.count == 4)
    for req in expectedVisibleRequests {
      let visibleReq = ImageRequest(
        resource: req.resource, access: req.access, preference: req.preference,
        environment: req.environment, maximumDimension: req.maximumDimension,
        priority: ImageRequest.interactivePriority, cachePolicy: req.cachePolicy)
      #expect(try await realLoader.preview(visibleReq)?.source == .memory)
    }

    // Now scroll the prefetched row on screen: RemoteImage hits memory cache with ZERO new HTTP fetches!
    let targetItemID2 = try #require(controller2.dataSource.itemIdentifier(for: targetIP))
    controller2.performSynchronousFarRestore(
      anchor: TimelineVisualAnchor(itemID: targetItemID2, intraRowOffset: 0), overrideUser: true)
    cv2.layoutIfNeeded()
    try await eventually("prefetched row cell materialized", timeout: .seconds(3)) {
      host2.view.layoutIfNeeded()
      return cv2.cellForItem(at: targetIP) != nil
    }
    for _ in 0..<8 { try await nextNativeFrame() }
    #expect(await transport.requestCount == countAfterPrefetch)
  }

  // MARK: - B2. Cancellation, Account Switch & Sensitive/Filtered Skipping on Collection Controller

  @Test(.timeLimit(.minutes(1)))
  func controllerPrefetchSkipsSensitiveAndFilteredAndCancelsOnAccountSwitch() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let queryA = QueryIdentity(account: owner.id, timeline: .home)
    let authorID = UserIdentity(userID: "gate-author")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Gate Author")
    author.username = .value("gate_author")

    var entries: [TimelineEntry] = []
    var posts: [PostPatch] = []
    var sort = 200_000
    for i in 0..<12 {
      let id = PostIdentity(postID: "pad-\(i)")
      var patch = PostPatch(id: id)
      patch.author = .value(authorID)
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: String(repeating: "Padding post \(i). ", count: 6),
            textRevision: "rev-pad-\(i)", indexUnit: .utf16)))
      posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: queryA, entryID: "entry-pad-\(i)"),
          sortIndex: String(sort),
          content: .item(.post(.present(id), repost: nil))))
      sort -= 10
    }

    // Offscreen item 12: masked sensitive media post (must NOT prefetch its media).
    let maskedID = PostIdentity(postID: "masked-post")
    let maskedURL = try #require(URL(string: "https://pbs.twimg.com/media/masked-only.jpg"))
    var maskedPatch = PostPatch(id: maskedID)
    maskedPatch.author = .value(authorID)
    maskedPatch.content = .value(
      .plain(TextDocument(rawText: "Sensitive post", textRevision: "rev-m", indexUnit: .utf16)))
    maskedPatch.media = .value([
      Media(
        id: .remote("masked-m"), kind: .image, previewURL: maskedURL, alt: nil,
        width: 600, height: 400, durationMilliseconds: nil, variants: [])
    ])
    maskedPatch.mediaWarning = .value(PostMediaWarning(title: "Sensitive", text: "Hidden"))
    posts.append(maskedPatch)
    entries.append(
      TimelineEntry(
        id: EntryIdentity(query: queryA, entryID: "entry-masked"),
        sortIndex: String(sort),
        content: .item(.post(.present(maskedID), repost: nil))))
    sort -= 10

    // Offscreen item 13: collapsed filtered post (must NOT prefetch avatar or media).
    let filteredID = PostIdentity(postID: "filtered-post")
    let filteredURL = try #require(URL(string: "https://pbs.twimg.com/media/filtered-only.jpg"))
    var filteredPatch = PostPatch(id: filteredID)
    filteredPatch.author = .value(authorID)
    filteredPatch.content = .value(
      .plain(
        TextDocument(
          rawText: "Contains blockedword here", textRevision: "rev-filt", indexUnit: .utf16)))
    filteredPatch.media = .value([
      Media(
        id: .remote("filtered-m"), kind: .image, previewURL: filteredURL, alt: nil,
        width: 600, height: 400, durationMilliseconds: nil, variants: [])
    ])
    posts.append(filteredPatch)
    entries.append(
      TimelineEntry(
        id: EntryIdentity(query: queryA, entryID: "entry-filtered"),
        sortIndex: String(sort),
        content: .item(.post(.present(filteredID), repost: nil))))
    sort -= 10

    // Offscreen item 14: ordinary media post (prefetch held until account switch).
    let normalID = PostIdentity(postID: "normal-post")
    let normalURL = try #require(URL(string: "https://pbs.twimg.com/media/normal-prefetch.jpg"))
    var normalPatch = PostPatch(id: normalID)
    normalPatch.author = .value(authorID)
    normalPatch.content = .value(
      .plain(TextDocument(rawText: "Normal media post", textRevision: "rev-n", indexUnit: .utf16)))
    normalPatch.media = .value([
      Media(
        id: .remote("normal-m"), kind: .image, previewURL: normalURL, alt: nil,
        width: 600, height: 400, durationMilliseconds: nil, variants: [])
    ])
    posts.append(normalPatch)
    entries.append(
      TimelineEntry(
        id: EntryIdentity(query: queryA, entryID: "entry-normal"),
        sortIndex: String(sort),
        content: .item(.post(.present(normalID), repost: nil))))

    var delta = EntityDelta()
    delta.users = [author]
    delta.posts = posts

    let loader = SchedulingRecordingImages(
      holdRequests: true, responseImage: try makeLoadedBlueImage())
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: SchedulingScriptedSource([(entries, delta), ([], EntityDelta())]))
    let preferences = try await makePreferences(autoplay: .never)
    let pool = InlinePlaybackPool()
    let model = TimelinePageModel()
    let state = OverlayHostState(account: owner, query: queryA)
    let compiledRules = try FilterRuleSet.compile([
      FilterRule(
        id: "warn-blockedword", order: 0,
        expression: FilterExpression(kind: .keyword, source: "blockedword", caseInsensitive: true),
        fields: .text, action: .warn)
    ]).get()
    let filters = TimelineFilters(
      account: owner.id, revision: 1, rules: compiledRules, settled: true)

    let (window, host, prevKey) = try mountWindow(
      OverlayTimelineHostView(
        state: state, reader: reader, images: loader,
        preferences: preferences, pool: pool, model: model
      )
      .environment(\.timelineFilters, filters))
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      prevKey?.makeKey()
      Task { await loader.finishAll() }
    }

    try await waitForNativeFrame(timeout: .seconds(5)) {
      host.view.layoutIfNeeded()
      guard let cv = self.findCollectionView(in: host.view) else { return false }
      return model.rows.count == 15 && cv.numberOfItems(inSection: 0) == 15
    }
    let cv = try #require(findCollectionView(in: host.view))
    let controller = try #require(cv.delegate as? TimelineCollectionViewController)

    // Prefetch masked sensitive (12), collapsed filtered (13), and normal media (14).
    controller.collectionView(
      cv,
      prefetchItemsAt: [
        IndexPath(item: 12, section: 0), IndexPath(item: 13, section: 0),
        IndexPath(item: 14, section: 0),
      ])

    let normalResolved = try ImageVariantResolver.resolve(normalURL)
    let maskedResolved = try ImageVariantResolver.resolve(maskedURL)
    let filteredResolved = try ImageVariantResolver.resolve(filteredURL)
    try await waitForNativeFrame(timeout: .seconds(3)) {
      await loader.requests(with: .background).contains {
        $0.resource.identity == normalResolved.identity
      }
    }
    // Masked sensitive media and collapsed filtered media must NEVER be prefetched.
    let allBackground = await loader.requests(with: .background)
    #expect(!allBackground.contains { $0.resource.identity == maskedResolved.identity })
    #expect(!allBackground.contains { $0.resource.identity == filteredResolved.identity })
    let normalKey = try #require(
      allBackground.first { $0.resource.identity == normalResolved.identity }.map(
        TimelineImagePrefetchKey.init))

    // Switching account cancels all active old-account prefetch tasks immediately.
    state.account = secondAccount
    state.query = QueryIdentity(account: secondAccount.id, timeline: .home)
    _ = try await loader.events.next(where: { $0 == .cancelled(normalKey) })
    #expect(controller.imagePrefetcher.activeTaskCount == 0)
  }

  @Test(.timeLimit(.minutes(1)))
  func controllerPrefetchCancellationTracksItemIdentityAcrossReorder() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let query = QueryIdentity(account: owner.id, timeline: .home)
    let authorID = UserIdentity(userID: "reorder-author")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Reorder Author")
    author.username = .value("reorder_author")

    func makeBatch(prependCount: Int) -> ([TimelineEntry], EntityDelta) {
      var entries: [TimelineEntry] = []
      var posts: [PostPatch] = []
      var sort = 300_000
      for i in 0..<prependCount {
        let id = PostIdentity(postID: "new-top-\(i)")
        var patch = PostPatch(id: id)
        patch.author = .value(authorID)
        patch.content = .value(
          .plain(
            TextDocument(
              rawText: "Prepended post \(i)", textRevision: "rev-nt-\(i)", indexUnit: .utf16)))
        posts.append(patch)
        entries.append(
          TimelineEntry(
            id: EntryIdentity(query: query, entryID: "entry-new-top-\(i)"),
            sortIndex: String(sort),
            content: .item(.post(.present(id), repost: nil))))
        sort -= 10
      }
      for i in 0..<22 {
        let id = PostIdentity(postID: "pad-r-\(i)")
        var patch = PostPatch(id: id)
        patch.author = .value(authorID)
        patch.content = .value(
          .plain(
            TextDocument(
              rawText: String(repeating: "Padding reorder row \(i). ", count: 6),
              textRevision: "rev-pr-\(i)", indexUnit: .utf16)))
        posts.append(patch)
        entries.append(
          TimelineEntry(
            id: EntryIdentity(query: query, entryID: "entry-pad-r-\(i)"),
            sortIndex: String(sort),
            content: .item(.post(.present(id), repost: nil))))
        sort -= 10
      }
      for (name, urlStr) in [
        ("rowA", "https://pbs.twimg.com/media/reorder-a.jpg"),
        ("rowB", "https://pbs.twimg.com/media/reorder-b.jpg"),
      ] {
        let id = PostIdentity(postID: name)
        var patch = PostPatch(id: id)
        patch.author = .value(authorID)
        patch.content = .value(
          .plain(
            TextDocument(rawText: "Media \(name)", textRevision: "rev-\(name)", indexUnit: .utf16)))
        let rowURL = URL(string: urlStr)!
        patch.media = .value([
          Media(
            id: .remote("m-\(name)"), kind: .image, previewURL: rowURL,
            alt: nil, width: 600, height: 400, durationMilliseconds: nil, variants: [])
        ])
        posts.append(patch)
        entries.append(
          TimelineEntry(
            id: EntryIdentity(query: query, entryID: "entry-\(name)"),
            sortIndex: String(sort),
            content: .item(.post(.present(id), repost: nil))))
        sort -= 10
      }
      var delta = EntityDelta()
      delta.users = [author]
      delta.posts = posts
      return (entries, delta)
    }

    let firstBatch = makeBatch(prependCount: 0)
    let secondBatch = makeBatch(prependCount: 2)
    let loader = SchedulingRecordingImages(
      holdRequests: true, responseImage: try makeLoadedBlueImage())
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: SchedulingScriptedSource([firstBatch, secondBatch]))
    let preferences = try await makePreferences(autoplay: .never)
    let pool = InlinePlaybackPool()
    let model = TimelinePageModel()
    let state = OverlayHostState(account: owner, query: query)

    let (window, host, prevKey) = try mountWindow(
      OverlayTimelineHostView(
        state: state, reader: reader, images: loader,
        preferences: preferences, pool: pool, model: model))
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      prevKey?.makeKey()
      Task { await loader.finishAll() }
    }

    try await waitForNativeFrame(timeout: .seconds(5)) {
      host.view.layoutIfNeeded()
      guard let cv = self.findCollectionView(in: host.view) else { return false }
      return model.rows.count == 24 && cv.numberOfItems(inSection: 0) == 24
    }
    let cv = try #require(findCollectionView(in: host.view))
    let controller = try #require(cv.delegate as? TimelineCollectionViewController)

    // Prefetch rowA (index 22) and rowB (index 23), well outside UIKit's automatic window.
    controller.collectionView(
      cv, prefetchItemsAt: [IndexPath(item: 22, section: 0), IndexPath(item: 23, section: 0)])
    let keyA = try ImageVariantResolver.resolve(
      try #require(URL(string: "https://pbs.twimg.com/media/reorder-a.jpg"))
    ).identity
    let keyB = try ImageVariantResolver.resolve(
      try #require(URL(string: "https://pbs.twimg.com/media/reorder-b.jpg"))
    ).identity
    try await waitForNativeFrame(timeout: .seconds(3)) {
      let reqs = await loader.requests(with: .background)
      return reqs.contains { $0.resource.identity == keyA }
        && reqs.contains { $0.resource.identity == keyB }
    }
    #expect(controller.imagePrefetcher.activeTaskCount == 2)

    // Refresh inserts 2 rows at the top: rowA moves 22 -> 24 and rowB moves 23 -> 25.
    model.load(.refresh, showLatest: true)
    try await waitForNativeFrame(timeout: .seconds(5)) {
      host.view.layoutIfNeeded()
      return model.rows.count == 26 && cv.numberOfItems(inSection: 0) == 26
    }

    // Cancelling index 22 (now a padding row, NOT rowA!) must NOT cancel rowA or rowB.
    controller.collectionView(cv, cancelPrefetchingForItemsAt: [IndexPath(item: 22, section: 0)])
    #expect(controller.imagePrefetcher.activeTaskCount == 2)

    // Cancelling rowA's new index (24) cancels ONLY rowA; rowB stays active.
    controller.collectionView(cv, cancelPrefetchingForItemsAt: [IndexPath(item: 24, section: 0)])
    try await waitForNativeFrame(timeout: .seconds(3)) {
      controller.imagePrefetcher.activeTaskCount == 1
    }
  }
}
