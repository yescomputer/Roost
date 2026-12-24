import CoreGraphics
import Foundation
import Testing

@testable import RoostUI

/// GIFs play beside each other and beside the scene's one video, and a carousel's last item can
/// be its current one.
@MainActor struct InlineGIFPlaybackTests {
  private static let viewport = CGRect(x: 0, y: 0, width: 400, height: 800)

  private static func tile(
    x: CGFloat = 0, y: CGFloat = 200, looping: Bool = true, current: Bool = true,
    manual: Bool = false, paused: Bool = false, autoplay: Bool = true
  ) -> InlinePlaybackCandidate {
    InlinePlaybackCandidate(
      id: UUID(), frame: CGRect(x: x, y: y, width: 200, height: 300),
      clipRect: CGRect(x: 0, y: y, width: 356, height: 300), isManual: manual,
      isPaused: paused, allowsAutoplay: autoplay, isCarouselCurrent: current, isLooping: looping)
  }

  @Test func everyGIFACarouselShowsPlays() {
    let tiles = [
      Self.tile(), Self.tile(x: 208, current: false), Self.tile(x: 416, current: false),
    ]
    let result = InlinePlaybackSelector.select(from: tiles, viewport: Self.viewport)
    #expect(result.selectedID == tiles[0].id)
    #expect(result.playingIDs == [tiles[0].id, tiles[1].id])
    #expect(result.visibleIDs == [tiles[0].id, tiles[1].id])
  }

  @Test func onlyOneVideoPlaysAndGIFsPlayBesideIt() {
    let video = Self.tile(y: 250, looping: false)
    let otherVideo = Self.tile(y: 40, looping: false)
    let hiddenVideo = Self.tile(x: 100, y: 250, looping: false, current: false)
    let gif = Self.tile(y: 450)
    let result = InlinePlaybackSelector.select(
      from: [video, otherVideo, hiddenVideo, gif], viewport: Self.viewport)
    #expect(result.playingIDs == [video.id, gif.id])
  }

  @Test func pausedAndManualOnlyGIFsStayStillAndPlayersAreBounded() {
    let paused = Self.tile(paused: true)
    let manualOnly = Self.tile(autoplay: false)
    let manual = Self.tile(manual: true, autoplay: false)
    let still = InlinePlaybackSelector.select(
      from: [paused, manualOnly, manual], viewport: Self.viewport)
    #expect(still.playingIDs == [manual.id] && still.isManualSelection)
    let many = (0..<8).map { _ in Self.tile() }
    let bounded = InlinePlaybackSelector.select(from: many, viewport: Self.viewport)
    #expect(bounded.playingIDs == Set(many.prefix(4).map(\.id)))
  }

  @Test func aNewVideoLeavesGIFsPlayingAndTheGalleryStopsThem() {
    let pool = InlinePlaybackPool()
    var stopped: [String] = []
    let ids = (0..<4).map { _ in UUID() }
    pool.claim(ids[0], as: .video) { stopped.append("video") }
    pool.claim(ids[1], as: .looping) { stopped.append("gif") }
    #expect(stopped.isEmpty)
    pool.claim(ids[2], as: .video) { stopped.append("next video") }
    #expect(stopped == ["video"])
    pool.claim(ids[3]) { stopped.append("gallery") }
    #expect(Set(stopped) == ["video", "gif", "next video"])
  }

  /// Six 200 pt items in a 356 pt column: the last one rests 156 pt short of its leading edge.
  @Test func theLastCarouselItemStaysCurrentAtTheEnd() {
    let snaps: [CGFloat] = [0, 208, 416, 624, 832, 884]
    #expect(PostMediaGeometry.carouselTargetIndex(snaps: snaps, current: 4, step: 1) == 5)
    #expect(PostMediaGeometry.carouselSettledIndex(snaps: snaps, offset: 884, current: 5) == 5)
    #expect(PostMediaGeometry.carouselSettledIndex(snaps: snaps, offset: 420, current: 0) == 2)
    #expect(PostMediaGeometry.carouselTargetIndex(snaps: snaps, current: 5, step: 1) == 5)
    #expect(PostMediaGeometry.carouselTargetIndex(snaps: snaps, current: 0, step: -1) == 0)
  }

  /// In a wide column the last three rest at the same offset: each can be current, and a swipe
  /// back moves.
  @Test func itemsRestingTogetherKeepTheCurrentOneAndSwipeBackMoves() {
    let snaps: [CGFloat] = [0, 208, 416, 500, 500, 500]
    for current in 3...5 {
      #expect(
        PostMediaGeometry.carouselSettledIndex(snaps: snaps, offset: 500, current: current)
          == current)
      #expect(PostMediaGeometry.carouselTargetIndex(snaps: snaps, current: current, step: -1) == 2)
    }
  }
}
