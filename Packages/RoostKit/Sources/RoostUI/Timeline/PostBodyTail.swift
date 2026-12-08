import SwiftUI

/// Where a collapsed post's last visible line gives way to the link that shows the rest, as on
/// X. The link follows the line's own end while it fits beside it; otherwise the line is cut
/// at a glyph and ends in an ellipsis before the link.
nonisolated struct PostBodyTail: Equatable {
  struct Metrics: Equatable {
    var link: CGFloat
    var ellipsis: CGFloat
    var gap: CGFloat
  }
  /// The line's glyphs are drawn up to here, on its reading side; nil draws the whole line.
  var cut: CGFloat?
  /// The left edge of the ellipsis that stands for the cut glyphs.
  var ellipsis: CGFloat?
  /// The link's left edge.
  var link: CGFloat
  /// The ellipsis that stands for the glyphs a cut removes.
  static let mark = "…"

  /// `line` and `glyphs` are the last line's horizontal extents and `bounds` the column's, all
  /// in one coordinate space.
  static func resolve(
    line: ClosedRange<CGFloat>, glyphs: [ClosedRange<CGFloat>], bounds: ClosedRange<CGFloat>,
    metrics: Metrics, rightToLeft: Bool
  ) -> PostBodyTail {
    let beside = metrics.gap + metrics.link
    if rightToLeft {
      if line.lowerBound - bounds.lowerBound >= beside {
        return PostBodyTail(link: line.lowerBound - beside)
      }
      let limit = bounds.lowerBound + beside + metrics.ellipsis
      let cut = glyphs.lazy.map(\.lowerBound).filter { $0 >= limit }.min() ?? line.upperBound
      let ellipsis = cut - metrics.ellipsis
      return PostBodyTail(cut: cut, ellipsis: ellipsis, link: ellipsis - beside)
    }
    if bounds.upperBound - line.upperBound >= beside {
      return PostBodyTail(link: line.upperBound + metrics.gap)
    }
    let limit = bounds.upperBound - beside - metrics.ellipsis
    let cut = glyphs.lazy.map(\.upperBound).filter { $0 <= limit }.max() ?? line.lowerBound
    return PostBodyTail(cut: cut, ellipsis: cut, link: cut + metrics.ellipsis + metrics.gap)
  }

  /// Whether a glyph with these extents stays on a line cut at `cut`.
  static func keeps(_ glyph: ClosedRange<CGFloat>, cut: CGFloat, rightToLeft: Bool) -> Bool {
    rightToLeft ? glyph.lowerBound >= cut : glyph.upperBound <= cut
  }

  /// The text view is as wide as its widest line and starts at the column's reading edge, so
  /// the column's far edge is `width` away from where the lines start.
  static func resolve(
    layout: Text.Layout, width: CGFloat, metrics: Metrics, rightToLeft: Bool
  ) -> PostBodyTail? {
    guard let last = layout.last else { return nil }
    let lines = layout.map { $0.typographicBounds.rect }
    let line = last.typographicBounds.rect
    let bounds: ClosedRange<CGFloat>
    if rightToLeft {
      let edge = lines.map(\.maxX).max() ?? line.maxX
      bounds = (edge - width)...edge
    } else {
      let edge = lines.map(\.minX).min() ?? line.minX
      bounds = edge...(edge + width)
    }
    return resolve(
      line: line.minX...line.maxX, glyphs: glyphs(of: last), bounds: bounds, metrics: metrics,
      rightToLeft: rightToLeft)
  }

  static func glyphs(of line: Text.Layout.Line) -> [ClosedRange<CGFloat>] {
    line.flatMap { run in
      run.map { glyph in
        let rect = glyph.typographicBounds.rect
        return rect.minX...rect.maxX
      }
    }
  }
}

/// Draws a collapsed post's text with room for the link at the end of its last line. Without
/// metrics the text draws as it is.
nonisolated struct PostBodyTailRenderer: TextRenderer {
  var metrics: PostBodyTail.Metrics?
  var width: CGFloat
  var size: CGFloat
  var rightToLeft: Bool

  func draw(layout: Text.Layout, in context: inout GraphicsContext) {
    guard let metrics, let last = layout.last,
      let tail = PostBodyTail.resolve(
        layout: layout, width: width, metrics: metrics, rightToLeft: rightToLeft),
      let cut = tail.cut, let ellipsis = tail.ellipsis
    else {
      for line in layout { context.draw(line) }
      return
    }
    for line in layout.dropLast() { context.draw(line) }
    for run in last {
      for glyph in run {
        let rect = glyph.typographicBounds.rect
        if PostBodyTail.keeps(rect.minX...rect.maxX, cut: cut, rightToLeft: rightToLeft) {
          context.draw(glyph)
        }
      }
    }
    let mark = context.resolve(Text(verbatim: PostBodyTail.mark).font(.system(size: size)))
    let measured = mark.measure(in: CGSize(width: CGFloat.infinity, height: .infinity))
    let baseline = last.typographicBounds.origin.y
    context.draw(
      mark,
      in: CGRect(
        origin: CGPoint(x: ellipsis, y: baseline - mark.firstBaseline(in: measured)),
        size: measured))
  }
}
