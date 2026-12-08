import Foundation

/// Saved row offsets may outlive changes in content or system insets. Programmatic restores
/// must stop inside the current scrollable content; ordinary touch elasticity remains native.
nonisolated struct ScrollOffsetRange: Equatable, Sendable {
  let contentHeight: Double
  let visibleHeight: Double
  let lower: Double
  let upper: Double
  init?(contentHeight: Double, visibleHeight: Double) {
    guard [contentHeight, visibleHeight].allSatisfy(\.isFinite),
      contentHeight >= 0, visibleHeight > 0
    else { return nil }
    self.contentHeight = contentHeight
    self.visibleHeight = visibleHeight
    // ScrollPosition points use the inset-adjusted position, with zero at the visible top.
    // The usable container height accounts for system chrome; adding insets again over-scrolls.
    lower = 0
    upper = max(lower, contentHeight - visibleHeight)
    guard upper.isFinite else { return nil }
  }
  func clamped(_ offset: Double) -> Double? {
    guard offset.isFinite else { return nil }
    return min(upper, max(lower, offset))
  }
  /// Geometry from the loading placeholder cannot correct a row in the loaded page.
  /// The content view and scroll view may report their new sizes in either order.
  func restoring(
    anchorOffset: Double, contentY: Double, measuredContentHeight: Double
  ) -> Double? {
    guard measuredContentHeight.isFinite, measuredContentHeight >= 0,
      abs(contentHeight - measuredContentHeight) <= 1
    else { return nil }
    // Content coordinates do not change when the scroll offset does. Never combine a row's
    // visible frame with a separately delivered scroll offset from another layout moment.
    return clamped(contentY + anchorOffset)
  }
}

/// The programmatic moves toward one restore target. Each move lays the lazy rows out again,
/// which can move the row once more, and SwiftUI resolves a kept point sometimes with and
/// sometimes without the top insets (seen on iOS 27). Moving again on every report then never
/// settles and holds the main thread in one layout pass until the system ends the app, so a
/// target gets a fixed number of moves.
nonisolated struct ScrollCorrectionMoves: Equatable, Sendable {
  enum Step: Equatable, Sendable {
    /// The page is at the target.
    case reached
    /// This move was asked for and the scroll view has not reported a position since.
    case requested
    case move
    /// The moves ran out; the page stays where the scroll view put it.
    case stop
  }
  static let limit = 8
  private(set) var count = 0
  /// SwiftUI keeps the last point it was moved to until it is replaced or the person scrolls.
  private(set) var keepsPoint = false
  private var requested: Double?
  /// The page reached its target at least once.
  private(set) var settled = false
  private var recovered = false
  /// A new target starts with every move available.
  mutating func reset() { self = Self() }
  /// The scroll view reported a position, so a move to the same point may be needed again.
  mutating func reported() { requested = nil }
  /// The kept point was replaced, so a later layout pass cannot apply it again.
  mutating func released() { keepsPoint = false }
  /// While rows above it are still being laid out, the anchor's row can report a frame far from
  /// where it ends up; a correction that settles on such a frame leaves the row off screen, and
  /// from there the row reports nothing more. The caller then asks for the row by identity,
  /// and this grants that once per target, with every move available again.
  mutating func recover() -> Bool {
    guard settled, !recovered else { return false }
    self = Self()
    recovered = true
    return true
  }
  mutating func step(toward target: Double, from current: Double) -> Step {
    guard abs(current - target) > 0.5 else {
      settled = true
      return .reached
    }
    if let requested, abs(requested - target) <= 0.5 { return .requested }
    guard count < Self.limit else { return .stop }
    count += 1
    requested = target
    keepsPoint = true
    return .move
  }
}
