import Testing

@testable import RoostUI

struct ScrollOffsetRangeTests {
  @Test func restorationWaitsForTheLoadedContentAndUsesAnAlreadyMeasuredTopRow() throws {
    let placeholder = try #require(
      ScrollOffsetRange(contentHeight: 712, visibleHeight: 713))
    #expect(
      placeholder.restoring(
        anchorOffset: 367, contentY: 0, measuredContentHeight: 1080) == nil)
    let loaded = try #require(
      ScrollOffsetRange(contentHeight: 1080, visibleHeight: 713))
    #expect(
      loaded.restoring(
        anchorOffset: 367, contentY: 0, measuredContentHeight: 712) == nil)
    #expect(
      loaded.restoring(
        anchorOffset: 367, contentY: 0, measuredContentHeight: 1080) == 367)
    #expect(
      loaded.restoring(
        anchorOffset: 207, contentY: 0, measuredContentHeight: 1080) == 207)
    #expect(
      loaded.restoring(
        anchorOffset: 367, contentY: 0, measuredContentHeight: .nan) == nil)
  }
  @Test func cachedBottomOffsetCannotRestorePastTheActualContentUnderTheTabBar() throws {
    let range = try #require(
      ScrollOffsetRange(contentHeight: 1080, visibleHeight: 713))
    // Actual device: top inset 160, raw content offset 207, normalized saved position 367.
    #expect(range.clamped(450) == 367)
    #expect(range.clamped(367) == 367)
    #expect(range.clamped(150) == 150)
    #expect(range.clamped(-240) == 0)
    let changedVisibleArea = try #require(
      ScrollOffsetRange(contentHeight: 1080, visibleHeight: 796))
    #expect(changedVisibleArea.clamped(367) == 284)
  }
  @Test func shortContentHasOnlyItsTopAndInvalidGeometryCannotMoveThePage() throws {
    let short = try #require(
      ScrollOffsetRange(contentHeight: 100, visibleHeight: 713))
    #expect(short.clamped(0) == 0)
    #expect(short.clamped(900) == 0)
    #expect(short.clamped(.infinity) == nil)
    #expect(short.clamped(.nan) == nil)
    #expect(
      ScrollOffsetRange(contentHeight: .infinity, visibleHeight: 713) == nil)
    #expect(
      ScrollOffsetRange(contentHeight: 100, visibleHeight: 0) == nil)
  }
  /// Simulator trace of the 2026-11-23 freeze: top inset 161, target 2271.62. After each move
  /// SwiftUI reported the target, then applied its kept point without the insets (2432.62).
  @Test func correctionThatKeepsBeingMovedAwayStopsAfterItsMoves() {
    var moves = ScrollCorrectionMoves()
    let target = 2271.6225603989337
    var stepped: [ScrollCorrectionMoves.Step] = []
    for _ in 0..<20 {
      stepped.append(moves.step(toward: target, from: target + 161))
      moves.reported()
      stepped.append(moves.step(toward: target, from: 2271.6666))
      moves.released()
    }
    #expect(stepped.filter { $0 == .move }.count == ScrollCorrectionMoves.limit)
    #expect(stepped.filter { $0 == .reached }.count == 20)
    #expect(stepped.last(where: { $0 != .reached }) == .stop)
    #expect(moves.step(toward: target, from: target + 161) == .stop)
    moves.reset()
    #expect(moves.step(toward: target, from: target + 161) == .move)
  }
  @Test func movesWaitForTheScrollViewAndKeepTheirPointUntilReleased() {
    var moves = ScrollCorrectionMoves()
    #expect(moves.step(toward: 400, from: 400.4) == .reached)
    #expect(!moves.keepsPoint)
    #expect(moves.step(toward: 400, from: 0) == .move)
    #expect(moves.keepsPoint)
    // Row, content and visibility callbacks repeat the same request before a report.
    #expect(moves.step(toward: 400.3, from: 0) == .requested)
    #expect(moves.count == 1)
    // The row moved again before the scroll view reported: that is a new move.
    #expect(moves.step(toward: 520, from: 0) == .move)
    moves.reported()
    #expect(moves.step(toward: 520, from: 360) == .move)
    #expect(moves.count == 3)
    #expect(moves.step(toward: 520, from: 520) == .reached)
    moves.released()
    #expect(!moves.keepsPoint)
    #expect(moves.count == 3)
  }
  @Test func aSettledCorrectionRecoversItsRowOnceWithEveryMoveAgain() {
    var moves = ScrollCorrectionMoves()
    // Nothing has settled yet, so there is nothing to recover from.
    #expect(moves.recover() == false)
    #expect(moves.step(toward: 1700, from: 0) == .move)
    moves.reported()
    #expect(moves.step(toward: 1700, from: 1700) == .reached)
    #expect(moves.recover() == true)
    #expect(moves.count == 0)
    #expect(!moves.keepsPoint)
    #expect(moves.step(toward: 434, from: 1700) == .move)
    moves.reported()
    #expect(moves.step(toward: 434, from: 434) == .reached)
    // Settling again does not grant the same target a second recovery.
    #expect(moves.recover() == false)
    moves.reset()
    #expect(moves.step(toward: 10, from: 10) == .reached)
    #expect(moves.recover() == true)
  }
}
