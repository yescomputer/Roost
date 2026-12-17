import SwiftUI

/// Places its items along a line and starts a new line when the next one does not fit, each
/// line's items centred on one another. Right-to-left layouts mirror it as SwiftUI mirrors any
/// layout.
struct FlowLayout: Layout {
  var spacing: CGFloat = 12
  var lineSpacing: CGFloat = 4

  private struct Line {
    var indices: [Int] = []
    var width: CGFloat = 0
    var height: CGFloat = 0
  }

  private func lines(width: CGFloat, sizes: [CGSize]) -> [Line] {
    var result: [Line] = []
    var current = Line()
    for (index, size) in sizes.enumerated() {
      let added = current.indices.isEmpty ? size.width : current.width + spacing + size.width
      if !current.indices.isEmpty, added > width {
        result.append(current)
        current = Line()
      }
      current.width = current.indices.isEmpty ? size.width : current.width + spacing + size.width
      current.height = max(current.height, size.height)
      current.indices.append(index)
    }
    if !current.indices.isEmpty { result.append(current) }
    return result
  }

  private func sizes(_ subviews: Subviews, width: CGFloat?) -> [CGSize] {
    subviews.map { subview in
      let ideal = subview.sizeThatFits(.unspecified)
      guard let width, ideal.width > width else { return ideal }
      return subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let sizes = sizes(subviews, width: proposal.width)
    let lines = lines(width: proposal.width ?? .infinity, sizes: sizes)
    let height =
      lines.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(0, lines.count - 1))
    let width = lines.map(\.width).max() ?? 0
    return CGSize(width: proposal.width ?? width, height: height)
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    let sizes = sizes(subviews, width: bounds.width)
    var y = bounds.minY
    for line in lines(width: bounds.width, sizes: sizes) {
      var x = bounds.minX
      for index in line.indices {
        let size = sizes[index]
        subviews[index].place(
          at: CGPoint(x: x, y: y + (line.height - size.height) / 2), anchor: .topLeading,
          proposal: ProposedViewSize(size))
        x += size.width + spacing
      }
      y += line.height + lineSpacing
    }
  }
}
