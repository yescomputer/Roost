import SwiftUI

/// The container owns the grid cell's size. A fill-scaled image may draw past these bounds,
/// but cannot enlarge the cell or move playback controls outside the available width.
struct MediaPreviewTile<Content: View>: View {
  let aspectRatio: CGFloat
  var maximumHeight: CGFloat? = nil
  @ViewBuilder let content: () -> Content

  var body: some View {
    MediaPreviewLayout(aspectRatio: aspectRatio, maximumHeight: maximumHeight) {
      Rectangle().fill(ReadingStyle.placeholderFill)
        .overlay {
          GeometryReader { geometry in
            content().frame(width: geometry.size.width, height: geometry.size.height)
              .clipped().contentShape(Rectangle())
          }
        }
        .clipped().contentShape(Rectangle())
    }
  }
}

private struct MediaPreviewLayout: Layout {
  let aspectRatio: CGFloat
  let maximumHeight: CGFloat?
  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width =
      proposal.width.flatMap { $0.isFinite ? max(0, $0) : nil }
      ?? PostRowMetrics.fallbackContentWidth
    return PostMediaGeometry.tileSize(
      width: width, aspectRatio: aspectRatio, maximumHeight: maximumHeight)
  }
  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    for view in subviews { view.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }
  }
}
