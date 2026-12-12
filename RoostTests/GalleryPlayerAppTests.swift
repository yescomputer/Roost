import AVFoundation
import AVKit
import Combine
import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostProtocol
import SwiftUI
import Testing
import UIKit

@testable import RoostMedia
@testable import RoostUI

private actor GalleryAppAccess: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) throws -> LoadedImage { throw ImageLoadError.unavailable }
}

@MainActor private final class GalleryAppPresentation: ObservableObject {
  @Published var item: GalleryItem?
  var closed = false
  init(_ item: GalleryItem) { self.item = item }
}
@MainActor private struct GalleryAppPresentationHost: View {
  @ObservedObject var presentation: GalleryAppPresentation
  let model: GalleryPlaybackModel
  let preferences: PreferencesModel
  var body: some View {
    Color.black.fullScreenCover(
      item: $presentation.item, onDismiss: { presentation.closed = true },
      content: { item in
        MediaGalleryView(
          item: item, images: GalleryAppAccess(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          playback: model
        )
        .transformEnvironment(\.readingServices) { $0.preferences = preferences }
        .environment(\.scenePhase, .active)
      })
  }
}

@MainActor private final class GalleryTestViewport: ObservableObject {
  @Published var size = CGSize(width: 390, height: 844)
}
@MainActor private struct GalleryViewportHost: View {
  @ObservedObject var viewport: GalleryTestViewport
  let item: GalleryItem
  let model: GalleryPlaybackModel
  var body: some View {
    MediaGalleryView(
      item: item, images: GalleryAppAccess(),
      environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
      playback: model
    )
    .environment(\.scenePhase, .active)
    .frame(width: viewport.size.width, height: viewport.size.height)
    .fixedSize()
  }
}

@Suite(.serialized) @MainActor struct GalleryPlayerAppTests {
  private enum Failure: Error { case timedOut(String) }
  private func eventually(_ name: String, _ condition: @escaping @MainActor () -> Bool) async throws
  {
    do { try await waitForNativeFrame { condition() } } catch TestWaitFailure.timedOut {
      throw Failure.timedOut(name)
    }
  }
  private func media(_ kind: MediaKind = .video, id: String = "synthetic-gallery") -> Media {
    Media(
      id: .remote(id), kind: kind,
      previewURL: kind == .image
        ? URL(string: "https://pbs.twimg.com/media/synthetic-gallery.png") : nil,
      alt: nil,
      width: 64, height: 32, durationMilliseconds: 1000,
      variants: [
        MediaVariant(
          url: URL(string: "https://video.twimg.com/synthetic-gallery.mp4")!,
          contentType: "video/mp4", bitrate: nil)
      ])
  }
  private func controller(in root: UIViewController) -> AVPlayerViewController? {
    if let player = root as? AVPlayerViewController { return player }
    return root.children.lazy.compactMap { controller(in: $0) }.first
  }
  private func controllers(in root: UIViewController) -> [AVPlayerViewController] {
    (root as? AVPlayerViewController).map { [$0] } ?? root.children.flatMap { controllers(in: $0) }
  }
  private func clip() throws -> URL {
    // Project-generated CandidatePreparation/video.mp4. Never requests a network media URL.
    let encoded =
      "AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAAIZnJlZQAAA8dtZGF0AAACrQYF//+p3EXpvebZSLeWLNgg2SPu73gyNjQgLSBjb3JlIDE2NCByMzEwOCAzMWUxOWY5IC0gSC4yNjQvTVBFRy00IEFWQyBjb2RlYyAtIENvcHlsZWZ0IDIwMDMtMjAyMyAtIGh0dHA6Ly93d3cudmlkZW9sYW4ub3JnL3gyNjQuaHRtbCAtIG9wdGlvbnM6IGNhYmFjPTEgcmVmPTMgZGVibG9jaz0xOjA6MCBhbmFseXNlPTB4MzoweDExMyBtZT1oZXggc3VibWU9NyBwc3k9MSBwc3lfcmQ9MS4wMDowLjAwIG1peGVkX3JlZj0xIG1lX3JhbmdlPTE2IGNocm9tYV9tZT0xIHRyZWxsaXM9MSA4eDhkY3Q9MSBjcW09MCBkZWFkem9uZT0yMSwxMSBmYXN0X3Bza2lwPTEgY2hyb21hX3FwX29mZnNldD0tMiB0aHJlYWRzPTEgbG9va2FoZWFkX3RocmVhZHM9MSBzbGljZWRfdGhyZWFkcz0wIG5yPTAgZGVjaW1hdGU9MSBpbnRlcmxhY2VkPTAgYmx1cmF5X2NvbXBhdD0wIGNvbnN0cmFpbmVkX2ludHJhPTAgYmZyYW1lcz0zIGJfcHlyYW1pZD0yIGJfYWRhcHQ9MSBiX2JpYXM9MCBkaXJlY3Q9MSB3ZWlnaHRiPTEgb3Blbl9nb3A9MCB3ZWlnaHRwPTIga2V5aW50PTI1MCBrZXlpbnRfbWluPTQgc2NlbmVjdXQ9NDAgaW50cmFfcmVmcmVzaD0wIHJjX2xvb2thaGVhZD00MCByYz1jcmYgbWJ0cmVlPTEgY3JmPTIzLjAgcWNvbXA9MC42MCBxcG1pbj0wIHFwbWF4PTY5IHFwc3RlcD00IGlwX3JhdGlvPTEuNDAgYXE9MToxLjAwAIAAAAAgZYiEABL//ujJ/MspLmdQrkeXSKdpxzCPR0j/rkHZk/EAAAAJQZojbEEP/qqW3gIATGF2YzYxLjE5LjEwMQACMEAOAAAACEGeQXiCPwxZARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcAAAAIAZ5iakEPD0gBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcBGCAHARggBwEYIAcAAAaCbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAA+gAAQAAAQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAwAAAqB0cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAAA+gAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAEAAAAAgAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAPoAAAgAAABAAAAAAIYbWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAABAAAAAQABVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAABw21pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAAYNzdGJsAAAAv3N0c2QAAAAAAAAAAQAAAK9hdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAEAAIABIAAAASAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAGP//AAAANWF2Y0MBZAAK/+EAGGdkAAqs2URbARAAAAMAEAAAAwCA8SJZYAEABmjr48siwP34+AAAAAAQcGFzcAAAAAEAAAABAAAAFGJ0cnQAAAAAAAAX0AAAF9AAAAAYc3R0cwAAAAAAAAABAAAABAAAEAAAAAAUc3RzcwAAAAAAAAABAAAAAQAAAChjdHRzAAAAAAAAAAMAAAABAAAgAAAAAAEAAEAAAAAAAgAAEAAAAAAoc3RzYwAAAAAAAAACAAAAAQAAAAIAAAABAAAAAgAAAAEAAAABAAAAJHN0c3oAAAAAAAAAAAAAAAQAAALVAAAADQAAAAwAAAAMAAAAHHN0Y28AAAAAAAAAAwAAADAAAAMnAAADXwAAAw10cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAACAAAAAAAAA+gAAAAAAAAAAAAAAAEBAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAPoAAAEAAABAAAAAAKFbWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAACsRAAAsERVxAAAAAAALWhkbHIAAAAAAAAAAHNvdW4AAAAAAAAAAAAAAABTb3VuZEhhbmRsZXIAAAACMG1pbmYAAAAQc21oZAAAAAAAAAAAAAAAJGRpbmYAAAAcZHJlZgAAAAAAAAABAAAADHVybCAAAAABAAAB9HN0YmwAAAB+c3RzZAAAAAAAAAABAAAAbm1wNGEAAAAAAAAAAQAAAAAAAAAAAAEAEAAAAACsRAAAAAAANmVzZHMAAAAAA4CAgCUAAgAEgICAF0AVAAAAAAENiAAABgQFgICABRIIVuUABoCAgAECAAAAFGJ0cnQAAAAAAAENiAAABgQAAAAgc3R0cwAAAAAAAAACAAAALAAABAAAAAABAAAARAAAADRzdHNjAAAAAAAAAAMAAAABAAAAAQAAAAEAAAACAAAACwAAAAEAAAADAAAAIQAAAAEAAADIc3RzegAAAAAAAAAAAAAALQAAABUAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAAAQAAAAEAAAABAAAABxzdGNvAAAAAAAAAAMAAAMSAAADMwAAA2sAAAAac2dwZAEAAAByb2xsAAAAAgAAAAH//wAAABxzYmdwAAAAAHJvbGwAAAABAAAALQAAAAEAAABhdWR0YQAAAFltZXRhAAAAAAAAACFoZGxyAAAAAAAAAABtZGlyYXBwbAAAAAAAAAAAAAAAACxpbHN0AAAAJKl0b28AAAAcZGF0YQAAAAEAAAAATGF2ZjYxLjcuMTAz"
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(
      "gallery-test-\(UUID()).mp4")
    try #require(Data(base64Encoded: encoded)).write(to: file, options: .atomic)
    return file
  }

  /// Opt-in measurements use a complete local clip and actual AVKit surfaces. They measure
  /// native first-frame readiness, not screen pixels, streaming, HLS or physical-device speed.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["ROOST_MEDIA_PERF"] == "1"))
  func repeatedLocalFirstFrameAndRemovalSamples() async throws {
    struct Sample: Encodable {
      let cycle: Int
      let firstFrameMilliseconds: Double
      let detachMilliseconds: Double
    }
    func milliseconds(_ duration: Duration) -> Double {
      Double(duration.components.seconds) * 1_000
        + Double(duration.components.attoseconds) / 1_000_000_000_000_000
    }
    let file = try clip()
    defer { try? FileManager.default.removeItem(at: file) }
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(rootView: AnyView(Color.black))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }
    let owner = AccountRef(id: AccountID(userID: "synthetic-performance"), sessionGeneration: 1)
    var samples: [Sample] = []
    for cycle in 0..<20 {
      let model = GalleryPlaybackModel(makeSession: { plan in
        MediaPlayerSession(
          PlaybackPlan(
            url: file, container: plan.container, preferredPeakBitRate: nil,
            loops: plan.loops, startsMuted: true), holdsAtEnd: true)
      })
      defer { model.stop() }
      let began = ContinuousClock.now
      await model.start(
        media: media(cycle.isMultiple(of: 2) ? .video : .animatedGIF),
        owner: owner, images: GalleryAppAccess())
      let player = try #require(model.player)
      host.rootView = AnyView(GalleryPlayerSurface(model: model).id(model.generation))
      try await eventually("repeat first frame") {
        guard let native = self.controller(in: host) else { return false }
        return native.player === player && native.isReadyForDisplay
          && native.viewIfLoaded?.window === window
      }
      let firstFrame = milliseconds(began.duration(to: .now))
      let native = try #require(controller(in: host))
      try await eventually("repeat playback advances before removal") {
        player.currentTime().seconds >= 0.5
      }
      let leaving = ContinuousClock.now
      host.rootView = AnyView(Color.black)
      try await eventually("repeat removal releases item") {
        native.player == nil && player.currentItem == nil && model.player == nil
      }
      samples.append(
        Sample(
          cycle: cycle, firstFrameMilliseconds: firstFrame,
          detachMilliseconds: milliseconds(leaving.duration(to: .now))))
    }
    let data = try JSONEncoder().encode(samples)
    let report = String(decoding: data, as: UTF8.self)
    Attachment.record(report, named: "local-media-performance.json")
    print("ROOST_LOCAL_MEDIA_PERFORMANCE=" + report)
  }

  @Test(arguments: [false, true])
  func landscapePresentationAndNaturalEndCloseUseTheSameActualPlayer(closeAtEnd: Bool) async throws
  {
    let file = try clip()
    defer { try? FileManager.default.removeItem(at: file) }
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    preferences.set(.landscapeVideoFullscreen, value: "on")
    preferences.set(.closeVideoAtEnd, value: closeAtEnd ? "on" : "off")
    await preferences.flush()
    let model = GalleryPlaybackModel(makeSession: { plan in
      MediaPlayerSession(
        PlaybackPlan(
          url: file, container: plan.container,
          preferredPeakBitRate: nil, loops: false, startsMuted: true), holdsAtEnd: true)
    })
    let owner = AccountRef(id: AccountID(userID: "synthetic-fullscreen-end"), sessionGeneration: 1)
    let presentation = GalleryAppPresentation(GalleryItem(media: media(), owner: owner))
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: GalleryAppPresentationHost(
        presentation: presentation, model: model, preferences: preferences))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }
    try await eventually("landscape fullscreen presentation") {
      guard let gallery = host.presentedViewController,
        let native = self.controller(in: gallery)
      else { return false }
      return gallery.presentedViewController == nil && native.view.window === window
        && model.displayIsLandscape == true
    }
    let actual = try #require(model.player)
    let gallery = try #require(host.presentedViewController)
    #expect(abs(gallery.view.bounds.width - window.bounds.width) < 1)
    #expect(abs(gallery.view.bounds.height - window.bounds.height) < 1)
    #expect(controllers(in: gallery).count == 1)
    if closeAtEnd {
      try await eventually("natural end returns from fullscreen and gallery") {
        presentation.closed && model.player == nil
      }
      #expect(presentation.item == nil && actual.currentItem == nil)
    } else {
      try await eventually("natural end retains the fullscreen item") { model.endEvent != nil }
      #expect(!presentation.closed && model.player === actual && actual.currentItem != nil)
    }
  }

  @Test func inlinePauseAndGalleryHandoffKeepTheActualLocalPlaybackPosition() async throws {
    let file = try clip()
    defer { try? FileManager.default.removeItem(at: file) }
    let owner = AccountRef(id: AccountID(userID: "synthetic-handoff"), sessionGeneration: 1)
    let scope = MediaPlaybackResumeScope(owner: owner)
    let placement = MediaPlaybackPlacement(
      entry: EntryIdentity(
        query: QueryIdentity(account: owner.id, timeline: .home), entryID: "entry"),
      child: "clip", post: PostIdentity(postID: "post"))
    let context = scope.context(placement)
    let factory: @MainActor (PlaybackPlan) -> any InlinePlaybackSession = { plan in
      MediaPlayerSession(
        PlaybackPlan(
          url: file, container: plan.container, preferredPeakBitRate: plan.preferredPeakBitRate,
          loops: plan.loops, startsMuted: plan.startsMuted,
          preferredShortEdge: plan.preferredShortEdge), holdsAtEnd: true)
    }
    let inline = InlinePlaybackModel(makeSession: factory)
    let gallery = GalleryPlaybackModel(makeSession: factory)
    let returned = InlinePlaybackModel(makeSession: factory)
    defer {
      inline.stop()
      gallery.stop()
      returned.stop()
    }
    let pool = InlinePlaybackPool()
    let environment = MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false)
    let item = media()
    await inline.start(
      media: item, owner: owner, images: GalleryAppAccess(), pool: pool,
      environment: environment, manual: true, context: context)
    inline.pause()
    let original = try #require(inline.player)
    #expect(!original.isMuted)
    try await eventually("inline local item ready") { original.currentItem?.status == .readyToPlay }
    _ = await original.seek(
      to: CMTime(seconds: 0.4, preferredTimescale: 600), toleranceBefore: .zero,
      toleranceAfter: .zero)
    let generation = inline.generation
    await inline.start(
      media: item, owner: owner, images: GalleryAppAccess(), pool: pool,
      environment: environment, manual: true, context: context)
    inline.pause()
    #expect(inline.player === original && inline.generation == generation)
    #expect(original.currentTime().seconds >= 0.35 && original.rate == 0)
    await gallery.start(
      media: item, owner: owner, images: GalleryAppAccess(), pool: pool, context: context)
    let fullscreen = try #require(gallery.player)
    #expect(original.currentItem == nil && fullscreen.currentTime().seconds >= 0.35)
    #expect(fullscreen.rate == 0)
    _ = await fullscreen.seek(
      to: CMTime(seconds: 0.7, preferredTimescale: 600), toleranceBefore: .zero,
      toleranceAfter: .zero)
    gallery.stop()
    await returned.start(
      media: item, owner: owner, images: GalleryAppAccess(), pool: pool,
      environment: environment, manual: false, context: context)
    let restored = try #require(returned.player)
    #expect(restored.currentTime().seconds >= 0.65 && restored.rate == 0)
    #expect(restored.isMuted)
    scope.invalidate()
    scope.activate()
    await returned.start(
      media: item, owner: owner, images: GalleryAppAccess(), pool: pool,
      environment: environment, manual: true, context: scope.context(placement))
    #expect(try #require(returned.player).currentTime().seconds < 0.2)
  }

  @Test func qualityReplacementKeepsActualPauseAndPositionAndUsesDecodedOrientation() async throws {
    let file = try clip()
    defer { try? FileManager.default.removeItem(at: file) }
    let model = GalleryPlaybackModel(makeSession: { plan in
      MediaPlayerSession(
        PlaybackPlan(
          url: file, container: plan.container,
          preferredPeakBitRate: plan.preferredPeakBitRate, loops: false, startsMuted: true),
        holdsAtEnd: true)
    })
    defer { model.stop() }
    let owner = AccountRef(id: AccountID(userID: "synthetic-quality"), sessionGeneration: 1)
    // High and standard can play the same file. Low needs a different, smaller variant.
    // Both sessions read the local clip so this only exercises the player's transition.
    let item = Media(
      id: .remote("synthetic-quality"), kind: .video, previewURL: nil, alt: nil,
      width: 64, height: 32, durationMilliseconds: 1000,
      variants: [
        MediaVariant(
          url: URL(string: "https://video.twimg.com/large.mp4")!,
          contentType: "video/mp4", bitrate: 1_500_000),
        MediaVariant(
          url: URL(string: "https://video.twimg.com/small.mp4")!,
          contentType: "video/mp4", bitrate: 400_000),
      ])
    await model.start(media: item, owner: owner, images: GalleryAppAccess(), quality: .high)
    let first = try #require(model.player)
    try await eventually("local item ready") { first.currentItem?.status == .readyToPlay }
    first.pause()
    _ = await first.seek(
      to: CMTime(seconds: 0.4, preferredTimescale: 600),
      toleranceBefore: .zero, toleranceAfter: .zero)
    let originalItem = try #require(first.currentItem)
    #expect(originalItem.preferredPeakBitRate == 6_000_000)
    await model.start(media: item, owner: owner, images: GalleryAppAccess(), quality: .standard)
    #expect(model.player === first && first.currentItem === originalItem)
    #expect(originalItem.preferredPeakBitRate == 2_000_000)
    #expect(first.rate == 0 && first.currentTime().seconds >= 0.35)

    await model.start(media: item, owner: owner, images: GalleryAppAccess(), quality: .low)
    let next = try #require(model.player)
    #expect(next !== first && first.currentItem == nil)
    #expect(next.rate == 0 && next.currentTime().seconds >= 0.35)
    #expect(model.displayIsLandscape == true)
    #expect(next.currentItem?.preferredPeakBitRate == 500_000)
  }

  @Test func landscapeUsesTheWholeViewportWithoutReplacingOrResumingThePlayer() async throws {
    let file = try clip()
    defer { try? FileManager.default.removeItem(at: file) }
    let model = GalleryPlaybackModel(makeSession: { plan in
      MediaPlayerSession(
        PlaybackPlan(
          url: file, container: plan.container, preferredPeakBitRate: nil,
          loops: false, startsMuted: true), holdsAtEnd: true)
    })
    let owner = AccountRef(id: AccountID(userID: "local-video-rotation"), sessionGeneration: 1)
    let viewport = GalleryTestViewport()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: GalleryViewportHost(
        viewport: viewport, item: GalleryItem(media: media(), owner: owner), model: model))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }
    try await eventually("portrait player ready") {
      self.controller(in: host)?.isReadyForDisplay == true
    }
    let native = try #require(controller(in: host))
    let player = try #require(model.player)
    player.pause()
    _ = await player.seek(
      to: CMTime(seconds: 0.4, preferredTimescale: 600),
      toleranceBefore: .zero, toleranceAfter: .zero)
    viewport.size = CGSize(width: 844, height: 390)
    try await eventually("landscape fills both viewport dimensions") {
      abs(native.view.bounds.width - 844) < 1 && abs(native.view.bounds.height - 390) < 1
    }
    #expect(controller(in: host) === native && model.player === player)
    #expect(controllers(in: host).count == 1 && presentation(in: host) == nil)
    #expect(player.rate == 0 && abs(player.currentTime().seconds - 0.4) < 0.05)
    #expect(native.videoGravity == .resizeAspect)
    // The local 2:1 clip fills the height; only aspect-ratio side bars remain.
    try await eventually("video fills one axis without extra letterboxing") {
      abs(native.videoBounds.height - native.view.bounds.height) < 1
    }
    viewport.size = CGSize(width: 390, height: 844)
    try await eventually("portrait keeps the same controller") { native.view.bounds.width < 400 }
    #expect(controller(in: host) === native && model.player === player && player.rate == 0)
  }

  @Test func decodedNaturalEndIsReportedButSeekingToTheEndDoesNotReportAnotherEnd() async throws {
    let file = try clip()
    defer { try? FileManager.default.removeItem(at: file) }
    let model = GalleryPlaybackModel(makeSession: { plan in
      MediaPlayerSession(
        PlaybackPlan(
          url: file, container: plan.container, preferredPeakBitRate: nil,
          loops: false, startsMuted: true), holdsAtEnd: true)
    })
    defer { model.stop() }
    await model.start(
      media: media(),
      owner: AccountRef(id: AccountID(userID: "synthetic-end"), sessionGeneration: 1),
      images: GalleryAppAccess())
    let player = try #require(model.player)
    try await eventually("natural end event") { model.endEvent != nil }
    let event = model.endEvent
    _ = await player.seek(to: .zero)
    player.pause()
    _ = await player.seek(to: CMTime(seconds: 1, preferredTimescale: 600))
    // Intentional negative observation window for delayed AVFoundation end notifications.
    try await ContinuousClock().sleep(for: .milliseconds(400))
    #expect(model.endEvent == event && player.currentItem != nil)
    _ = await player.seek(to: .zero)
    player.play()
    try await eventually("replayed natural end event") { model.endEvent != event }
  }

  @Test func aCompleteLocalGifActuallyAdvancesItsLoopingPlayer() async throws {
    let file = try clip()
    defer { try? FileManager.default.removeItem(at: file) }
    let model = GalleryPlaybackModel(makeSession: { plan in
      MediaPlayerSession(
        PlaybackPlan(
          url: file, container: plan.container, preferredPeakBitRate: nil, loops: plan.loops,
          startsMuted: true), holdsAtEnd: true)
    })
    defer { model.stop() }
    let owner = AccountRef(id: AccountID(userID: "synthetic-gif"), sessionGeneration: 1)
    await model.start(media: media(.animatedGIF), owner: owner, images: GalleryAppAccess())
    let player = try #require(model.player)
    try await eventually("GIF local decode and playback") {
      player.currentItem?.status == .readyToPlay && player.rate > 0
        && player.currentTime().seconds > 0.15
    }
  }

  @Test func collectionSwitchReleasesPlayerAndRestoresOnlySameOwnersProgress() async throws {
    let file = try clip()
    defer { try? FileManager.default.removeItem(at: file) }
    let model = GalleryPlaybackModel(makeSession: { plan in
      MediaPlayerSession(
        PlaybackPlan(
          url: file, container: plan.container, preferredPeakBitRate: nil, loops: false,
          startsMuted: true), holdsAtEnd: true)
    })
    defer { model.stop() }
    let owner = AccountRef(id: AccountID(userID: "synthetic-gallery"), sessionGeneration: 1)
    let first = media()
    let second = Media(
      id: .remote("synthetic-second"), kind: .video, previewURL: nil, alt: nil, width: 64,
      height: 32, durationMilliseconds: 1000, variants: first.variants)
    await model.start(media: first, owner: owner, images: GalleryAppAccess())
    let initial = try #require(model.player)
    try await eventually("local first clip ready") { initial.currentItem?.status == .readyToPlay }
    initial.pause()
    _ = await initial.seek(
      to: CMTime(seconds: 0.4, preferredTimescale: 600), toleranceBefore: .zero,
      toleranceAfter: .zero)
    model.leavePage()
    #expect(model.player == nil && initial.rate == 0)
    await model.start(media: second, owner: owner, images: GalleryAppAccess())
    model.leavePage()
    await model.start(media: first, owner: owner, images: GalleryAppAccess())
    let restored = try #require(model.player)
    restored.pause()
    #expect(restored !== initial && restored.currentTime().seconds >= 0.35)
    let other = AccountRef(id: AccountID(userID: "synthetic-other"), sessionGeneration: 1)
    await model.start(media: first, owner: other, images: GalleryAppAccess())
    let cleared = try #require(model.player)
    cleared.pause()
    #expect(cleared.currentTime().seconds < 0.2)
  }

  @Test func pagedGalleryDisplaysOnlyTheMatchingLocalPlayerAfterEachSelection() async throws {
    let file = try clip()
    defer { try? FileManager.default.removeItem(at: file) }
    let model = GalleryPlaybackModel(makeSession: { plan in
      MediaPlayerSession(
        PlaybackPlan(
          url: file, container: plan.container, preferredPeakBitRate: nil,
          loops: plan.loops, startsMuted: true), holdsAtEnd: true)
    })
    let owner = AccountRef(id: AccountID(userID: "synthetic-paging"), sessionGeneration: 1)
    let photo = media(.image, id: "photo")
    let gif = media(.animatedGIF, id: "gif")
    let video = media(.video, id: "video")
    let gallery = GalleryItem(media: photo, owner: owner, collection: [photo, gif, video])
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: AnyView(
        MediaGalleryView(
          item: gallery, images: GalleryAppAccess(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false), playback: model)))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }
    for selected in [gif, video, gif] {
      gallery.selectedID = selected.id
      do {
        try await eventually("paged matching player and decoded first frame") {
          guard model.presents(selected, owner: owner),
            let native = self.controllers(in: host).first(where: { $0.player === model.player })
          else {
            return false
          }
          return native.player === model.player && native.isReadyForDisplay
            && native.viewIfLoaded?.window === window
            && abs(native.view.convert(native.view.bounds, to: window).midX - window.bounds.midX)
              < 1
        }
      } catch {
        let native = controllers(in: host).first { $0.player === model.player }
        print(
          "Paged gallery diagnostic: kind=\(selected.kind) phase=\(model.phase) matching=\(model.presents(selected, owner: owner)) native=\(native != nil) samePlayer=\(native?.player === model.player) ready=\(native?.isReadyForDisplay == true) attached=\(native?.viewIfLoaded?.window === window) time=\(model.player?.currentTime().seconds ?? -1) status=\(String(describing: model.player?.currentItem?.status)) children=\(host.children.map { String(describing: type(of: $0)) })"
        )
        throw error
      }
      #expect(!model.presents(selected == gif ? video : gif, owner: owner))
    }
  }

  @Test func nativeControllerPlaysPausesAndReleasesItsActualLocalItem() async throws {
    let file = try clip()
    defer { try? FileManager.default.removeItem(at: file) }
    var actualSession: MediaPlayerSession?
    let model = GalleryPlaybackModel(makeSession: { plan in
      let session = MediaPlayerSession(
        PlaybackPlan(
          url: file, container: plan.container, preferredPeakBitRate: plan.preferredPeakBitRate,
          loops: false, startsMuted: true), holdsAtEnd: true)
      actualSession = session
      return session
    })
    let owner = AccountRef(id: AccountID(userID: "synthetic-gallery"), sessionGeneration: 1)
    await model.start(media: media(), owner: owner, images: GalleryAppAccess())
    let player = try #require(model.player)
    let item = try #require(player.currentItem)
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: AnyView(GalleryPlayerSurface(model: model).id(model.generation)))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }
    try await eventually("native controller window attachment") {
      self.controller(in: host)?.viewIfLoaded?.window === window
    }
    let native = try #require(controller(in: host))
    #expect(native.player === player)
    #expect(native.showsPlaybackControls)
    #expect(!native.canStartPictureInPictureAutomaticallyFromInline)
    #expect(
      native.allowsPictureInPicturePlayback
        == AVPictureInPictureController.isPictureInPictureSupported())
    Attachment.record(
      "PiP supported: \(AVPictureInPictureController.isPictureInPictureSupported())",
      named: "gallery-public-pip-capability")
    try await eventually("local asset ready and playback time advanced") {
      item.status == .readyToPlay && player.currentTime().seconds > 0.05
    }
    model.sceneChanged(.background)
    #expect(player.rate == 0)
    #expect(model.player === player)
    model.sceneChanged(.active)
    #expect(player.rate == 0)
    #expect(model.player === player)
    _ = await player.seek(to: .zero)
    player.play()
    try await eventually("replay reaches the end while retaining the item") {
      player.currentTime().seconds >= 0.95 && player.rate == 0
    }
    #expect(player.currentItem === item)
    #expect(player.actionAtItemEnd == .pause)
    host.rootView = AnyView(Color.black)
    try await eventually("SwiftUI removal dismantles the controller and session") {
      model.phase == .idle && native.player == nil && actualSession?.player?.currentItem == nil
    }
    #expect(native.player == nil)
    #expect(native.delegate == nil)
    #expect(actualSession?.player?.currentItem == nil)
    #expect(model.player == nil)
    #expect(!model.allowsPictureInPicture)
  }

  @Test func detachedAndExpiredNativeRestoreCompletesOnceWithoutRevivingPlayback() async throws {
    let file = try clip()
    defer { try? FileManager.default.removeItem(at: file) }
    let model = GalleryPlaybackModel(makeSession: { plan in
      MediaPlayerSession(
        PlaybackPlan(
          url: file, container: plan.container,
          preferredPeakBitRate: nil, loops: false, startsMuted: true), holdsAtEnd: true)
    })
    await model.start(
      media: media(),
      owner: AccountRef(
        id: AccountID(userID: "synthetic-gallery"), sessionGeneration: 1),
      images: GalleryAppAccess())
    let coordinator = GalleryPlayerSurface.Coordinator(model: model, token: model.generation)
    let native = AVPlayerViewController()
    var completions = [Bool]()
    coordinator.playerViewController(
      native,
      restoreUserInterfaceForPictureInPictureStopWithCompletionHandler: { completions.append($0) })
    try await eventually("detached native restore completed") { completions.count == 1 }
    #expect(completions == [false])
    model.stop()
    coordinator.playerViewControllerDidStartPictureInPicture(native)
    coordinator.playerViewController(
      native,
      restoreUserInterfaceForPictureInPictureStopWithCompletionHandler: { completions.append($0) })
    try await eventually("expired native restore completed") { completions.count == 2 }
    #expect(completions == [false, false])
    #expect(model.phase == .idle)
    #expect(model.player == nil)
  }
  private func presentation(in root: UIViewController) -> UIViewController? {
    if let presentation = root.presentedViewController { return presentation }
    return root.children.lazy.compactMap { presentation(in: $0) }.first
  }
  private func controls(in view: UIView) -> [UIControl] {
    ((view as? UIControl).map { [$0] } ?? [])
      + view.subviews.flatMap { controls(in: $0) }
  }

  @Test func nativeFullScreenAndReturnKeepTheGalleryPlayerAndPosition() async throws {
    let file = try clip()
    defer { try? FileManager.default.removeItem(at: file) }
    let model = GalleryPlaybackModel(makeSession: { plan in
      MediaPlayerSession(
        PlaybackPlan(
          url: file, container: plan.container,
          preferredPeakBitRate: nil, loops: false, startsMuted: true), holdsAtEnd: true)
    })
    let owner = AccountRef(id: AccountID(userID: "synthetic-gallery"), sessionGeneration: 1)
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: AnyView(
        MediaGalleryView(
          item: GalleryItem(media: media(), owner: owner), images: GalleryAppAccess(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          playback: model)))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }
    try await eventually("whole gallery controller attached") {
      self.controller(in: host)?.viewIfLoaded?.window === window && model.player != nil
    }
    let native = try #require(controller(in: host))
    let player = try #require(model.player)
    try await eventually("whole gallery local item ready") {
      player.currentItem?.status == .readyToPlay
    }
    player.pause()
    _ = await player.seek(to: .zero)
    player.play()
    // Public UIControl actions on the accessibility-identified native button observed on this SDK.
    try await eventually("native full-screen controls loaded") {
      controls(in: native.view).contains { $0.accessibilityIdentifier == "Fullscreen Button" }
    }
    let fullScreenButton = try #require(
      controls(in: native.view).first { $0.accessibilityIdentifier == "Fullscreen Button" })
    fullScreenButton.sendActions(
      for: fullScreenButton.allControlEvents.contains(.primaryActionTriggered)
        ? .primaryActionTriggered : .touchUpInside)
    try await eventually("AVKit actual full-screen presentation") {
      guard let fullScreen = self.presentation(in: host) else { return false }
      return fullScreen.transitionCoordinator == nil && fullScreen.viewIfLoaded?.window != nil
    }
    #expect(model.player === player)
    #expect(model.phase == .playing)
    #expect(player.currentItem != nil)
    let position = player.currentTime()
    let fullScreen = try #require(presentation(in: host))
    fullScreen.dismiss(animated: false)
    try await eventually("AVKit returns to the same gallery") {
      self.presentation(in: host) == nil && native.transitionCoordinator == nil
    }
    #expect(model.player === player)
    #expect(player.currentTime() >= position)
    host.rootView = AnyView(Color.black)
    try await eventually("whole gallery removal releases native playback") {
      model.phase == .idle && native.player == nil && player.currentItem == nil
    }
  }

}
