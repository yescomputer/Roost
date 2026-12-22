import Foundation
import Observation
import SwiftUI

/// The height of a bar a page keeps over its own bottom edge (a post's reply bar), as the tab's
/// bottom notice host sees it. The host lifts its card over that bar instead of taking room
/// under it, so the bar never moves when a notice comes or goes. One per tab's notice host,
/// handed to its pages in `postContext.bottomBarClearance`; the page shown claims it, and
/// a page that leaves only gives back what it claimed, so a page pushed over another, appearing
/// before the other disappears, keeps its own claim.
@MainActor @Observable
final class BottomBarClearance {
  private(set) var height: CGFloat = 0
  /// Whether the host's card is up; a page's own floating capsule waits until it has gone, so
  /// the two glass shapes never lie over each other.
  var showsNotice = false
  @ObservationIgnored private var owner: UUID?

  func claim(_ owner: UUID, height: CGFloat) {
    self.owner = owner
    let next = height.isFinite && height > 0.5 ? height : 0
    if abs(self.height - next) > 0.5 { self.height = next }
  }

  func release(_ owner: UUID) {
    guard self.owner == owner else { return }
    self.owner = nil
    if height != 0 { height = 0 }
  }
}

/// Lays out the bottom notice card in its safe-area inset. Over a page's own bottom bar the inset
/// takes no room and the card floats just above that bar; otherwise the inset is as tall as the
/// card, which then sits on the page's bottom edge. One child, so the card keeps its identity
/// (and its timers) when a page with a bar is pushed or popped under it.
struct NoticeLiftLayout: Layout {
  let lift: CGFloat
  /// The room the inset takes and how far above its bottom the card's bottom sits.
  nonisolated static func placement(cardHeight: CGFloat, lift: CGFloat) -> (
    room: CGFloat, raise: CGFloat
  ) {
    lift > 0 ? (0, lift) : (cardHeight, 0)
  }
  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let card =
      subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
      ?? .zero
    let room = Self.placement(cardHeight: card.height, lift: lift).room
    return CGSize(width: proposal.width ?? card.width, height: room)
  }
  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    for subview in subviews {
      let card = subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
      let raise = Self.placement(cardHeight: card.height, lift: lift).raise
      subview.place(
        at: CGPoint(x: bounds.minX, y: bounds.maxY - raise), anchor: .bottomLeading,
        proposal: ProposedViewSize(width: bounds.width, height: card.height))
    }
  }
}
