import AVFoundation
import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostProtocol
import SwiftUI
import Testing

@testable import RoostUI

private actor HoldRateImageFixture: ImageLoading {
  func validateAccess(_ access: ImageAccess) throws {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) throws -> LoadedImage { throw ImageLoadError.unavailable }
}

@MainActor private final class HoldRateSessionFixture: InlinePlaybackSession {
  let player: AVPlayer?
  var onFailure: (@MainActor @Sendable () -> Void)?
  var onEnd: (@MainActor @Sendable () -> Void)?
  var onControl: (@MainActor @Sendable (PlaybackControl) -> Void)?
  var position: Double? { 1.0 }
  init(player: AVPlayer) { self.player = player }
  func play() {
    player?.rate = 1.0
    onControl?(.playing)
  }
  func pause() {
    player?.rate = 0.0
    onControl?(.paused)
  }
  func seek(to seconds: Double) async {}
  func stop() {
    player?.rate = 0.0
    onFailure = nil
    onEnd = nil
    onControl = nil
  }
}

@MainActor private final class HoldRateLeaseFixture: GalleryAudioLease {
  func release() {}
}

struct VideoHoldPlaybackRateTests {
  @Test func holdRateBeginsAtDoubleSlidesThroughStepsAndRestoresPriorRate() {
    var model = VideoHoldPlaybackRateModel()
    #expect(!model.isActive)

    let started = model.begin(currentRate: 1.25)
    #expect(model.isActive)
    #expect(started == 2.0)

    // Sliding right increases rate by stepWidth increments up to 3.0x.
    #expect(model.update(horizontalTranslation: 45) == 2.5)
    #expect(model.update(horizontalTranslation: 160) == 3.0)

    // Sliding left decreases smoothly down to 0.5x without going out of bounds.
    #expect(model.update(horizontalTranslation: -42) == 1.5)
    #expect(model.update(horizontalTranslation: -85) == 1.25)
    #expect(model.update(horizontalTranslation: -500) == 0.5)

    // Non-finite translation leaves current rate intact.
    #expect(model.update(horizontalTranslation: .nan) == 0.5)

    let restored = model.end()
    #expect(restored == 1.25)
    #expect(!model.isActive)
    #expect(model.end() == nil)
  }

  @Test func rateFormattingPreservesWholeAndQuarterSteps() {
    let english = Locale(identifier: "en_US")
    #expect(VideoHoldPlaybackRateModel.formattedRate(2.0, locale: english) == "2.0×")
    #expect(VideoHoldPlaybackRateModel.formattedRate(1.5, locale: english) == "1.5×")
    #expect(VideoHoldPlaybackRateModel.formattedRate(1.25, locale: english) == "1.25×")
    #expect(VideoHoldPlaybackRateModel.formattedRate(0.75, locale: english) == "0.75×")
    // The decimal separator follows the locale.
    let german = Locale(identifier: "de_DE")
    #expect(VideoHoldPlaybackRateModel.formattedRate(1.25, locale: german) == "1,25×")
  }

  @Test @MainActor func galleryPlaybackModelAppliesHoldSpeedAndResetsOnBackgroundOrFullScreen()
    async
  {
    let player = AVPlayer()
    let owner = AccountRef(id: AccountID(userID: "u-1"), sessionGeneration: 1)
    let media = Media(
      id: .remote("v-1"), kind: .video, previewURL: nil, alt: nil, width: 1280,
      height: 720, durationMilliseconds: 10_000,
      variants: [
        MediaVariant(
          url: URL(string: "https://video.twimg.com/ext_tw_video/1/pu/vid/720x1280/test.mp4")!,
          contentType: "video/mp4", bitrate: 1_200_000)
      ])
    let gallery = GalleryPlaybackModel(
      makeSession: { _ in HoldRateSessionFixture(player: player) },
      acquireAudio: { HoldRateLeaseFixture() },
      supportsPiP: { false })
    await gallery.start(media: media, owner: owner, images: HoldRateImageFixture())
    let generation = gallery.generation
    gallery.readyForDisplay(true, generation: generation)

    gallery.beginHoldPlaybackRate()
    #expect(gallery.isHoldingPlaybackRate)
    #expect(gallery.activeHoldPlaybackRate == 2.0)

    gallery.updateHoldPlaybackRate(horizontalTranslation: 45)
    #expect(gallery.activeHoldPlaybackRate == 2.5)

    // Entering native full screen cancels the temporary hold rate cleanly.
    gallery.nativeFullScreenChanged(true, generation: generation)
    #expect(!gallery.isHoldingPlaybackRate)

    gallery.nativeFullScreenChanged(false, generation: generation)
    gallery.beginHoldPlaybackRate()
    #expect(gallery.isHoldingPlaybackRate)

    // Backgrounding also resets hold state.
    gallery.sceneChanged(.background)
    #expect(!gallery.isHoldingPlaybackRate)
  }
}
