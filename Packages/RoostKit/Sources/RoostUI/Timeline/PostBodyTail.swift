import CoreGraphics

/// Where a collapsed post's last visible line gives way to the link that shows the rest, as on
/// X. The link follows the line's own end while it fits beside it; otherwise the line is cut
/// at a glyph/grapheme boundary and ends in an ellipsis before the link.
nonisolated struct PostBodyTail: Equatable, Hashable, Sendable {
  struct Metrics: Equatable, Hashable, Sendable {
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
    // A blank last line (the gap between two paragraphs) has nothing to keep a gap from: the
    // link starts the line where its text would, flush with the lines above.
    if glyphs.isEmpty {
      return PostBodyTail(link: rightToLeft ? line.lowerBound - metrics.link : line.upperBound)
    }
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
}
