import SwiftUI

/// A user scroll can reach an already-visible bottom without another threshold crossing.
/// The phase callback's geometry also covers a final sample delivered after scrolling stops.
nonisolated struct TimelinePaginationTrigger {
  private var requested = false
  mutating func phaseChanged(
    from previousPhase: ScrollPhase, to phase: ScrollPhase, nearBottom: Bool
  ) -> Bool {
    if phase != previousPhase,
      phase == .interacting || (phase == .decelerating && previousPhase != .interacting)
    {
      requested = false
    }
    return shouldLoadOlder(nearBottom: nearBottom, phase: phase, previousPhase: previousPhase)
  }
  func shouldLoadOlder(
    nearBottom: Bool, phase: ScrollPhase, previousPhase: ScrollPhase? = nil
  ) -> Bool {
    guard !requested, nearBottom else { return false }
    switch phase {
    case .interacting, .decelerating: return true
    case .idle: return previousPhase == .interacting || previousPhase == .decelerating
    default: return false
    }
  }
  // Consume only an accepted request. A refused one can still start at the gesture's end.
  mutating func didRequest() { requested = true }
}
