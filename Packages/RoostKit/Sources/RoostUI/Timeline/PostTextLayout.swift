import CoreGraphics
import Foundation
import RoostDomain
import RoostText

#if canImport(UIKit)
  import UIKit
  typealias PostTextPlatformFont = UIFont
  typealias PostTextPlatformColor = UIColor
#elseif canImport(AppKit)
  import AppKit
  typealias PostTextPlatformFont = NSFont
  typealias PostTextPlatformColor = NSColor
#endif

/// Platform-independent description of a styled/link UTF-16 run extracted from `AttributedString`.
nonisolated struct PostTextStyleRun: Hashable, Sendable {
  let utf16Location: Int
  let utf16Length: Int
  let link: URL?
  let bold: Bool
  let italic: Bool
  let strikethrough: Bool
  let code: Bool
}

/// Clickable link hit region in layout coordinates (top-left origin, points).
nonisolated struct PostTextLinkTarget: Equatable, Sendable {
  let url: URL
  let utf16Location: Int
  let utf16Length: Int
  let rects: [CGRect]
  let displayText: String
}

/// Metrics for one laid-out visible line in layout coordinates.
nonisolated struct PostTextLineMetrics: Equatable, Sendable {
  let rect: CGRect
  let usedRect: CGRect
  let baselineY: CGFloat
  let visualHeight: CGFloat
  let glyphLocation: Int
  let glyphLength: Int
  let charLocation: Int
  let charLength: Int
  let rightToLeft: Bool
}

/// Resolved tail placement ("…" and "Show more") on the last visible line of a truncated post.
nonisolated struct PostTextTailPlacement: Equatable, Sendable {
  let tail: PostBodyTail
  let ellipsisBaselineY: CGFloat
  let lastLineMidY: CGFloat
  let lastLineRect: CGRect
  let keptLastLineGlyphRanges: [NSRange]
}

/// Quantized cache key for a single TextKit body layout. Independent of ink/link colors so
/// appearance or accent changes re-tint without re-running layout.
nonisolated struct PostTextLayoutKey: Hashable, Sendable {
  let plainText: String
  let runs: [PostTextStyleRun]
  let widthHalfPoints: Int
  let fontSizeHalfPoints: Int
  let lineSpacingHalfPoints: Int
  let lineLimit: Int?
  let defaultRightToLeft: Bool
  let tailMetrics: PostBodyTail.Metrics?

  init(
    plainText: String,
    runs: [PostTextStyleRun],
    width: CGFloat,
    fontSize: CGFloat,
    lineSpacing: CGFloat,
    lineLimit: Int?,
    defaultRightToLeft: Bool,
    tailMetrics: PostBodyTail.Metrics?
  ) {
    self.plainText = plainText
    self.runs = runs
    self.widthHalfPoints = max(2, Int((width * 2).rounded()))
    self.fontSizeHalfPoints = max(2, Int((fontSize * 2).rounded()))
    self.lineSpacingHalfPoints = max(0, Int((lineSpacing * 2).rounded()))
    self.lineLimit = lineLimit
    self.defaultRightToLeft = defaultRightToLeft
    self.tailMetrics = tailMetrics
  }

  var width: CGFloat { CGFloat(widthHalfPoints) / 2.0 }
  var fontSize: CGFloat { CGFloat(fontSizeHalfPoints) / 2.0 }
  var lineSpacing: CGFloat { CGFloat(lineSpacingHalfPoints) / 2.0 }
}

/// Extracts plain text and UTF-16 runs from `AttributedString` once per layout lookup, and builds
/// the shared `NSAttributedString` used by both non-selectable TextKit drawing and selectable
/// detail `UITextView`.
nonisolated enum PostTextAttributedStringBuilder {
  static func extract(_ attributed: AttributedString) -> (String, [PostTextStyleRun]) {
    let plain = String(attributed.characters)
    guard !plain.isEmpty else { return ("", []) }
    var runs: [PostTextStyleRun] = []
    var utf16Offset = 0
    for run in attributed.runs {
      let slice = attributed[run.range]
      let length = slice.characters.reduce(0) { $0 + $1.utf16.count }
      defer { utf16Offset += length }
      guard length > 0 else { continue }
      let link = run.link
      let intent = run.inlinePresentationIntent ?? []
      let bold = intent.contains(.stronglyEmphasized)
      let italic = intent.contains(.emphasized)
      let strikethrough = intent.contains(.strikethrough)
      let code = intent.contains(.code)
      if link != nil || bold || italic || strikethrough || code {
        runs.append(
          PostTextStyleRun(
            utf16Location: utf16Offset,
            utf16Length: length,
            link: link,
            bold: bold,
            italic: italic,
            strikethrough: strikethrough,
            code: code))
      }
    }
    return (plain, runs)
  }

  static func systemFont(
    size: CGFloat, bold: Bool = false, italic: Bool = false, code: Bool = false
  ) -> PostTextPlatformFont {
    #if canImport(UIKit)
      if code {
        return UIFont.monospacedSystemFont(ofSize: size, weight: bold ? .bold : .regular)
      }
      if bold && italic {
        let base = UIFont.systemFont(ofSize: size)
        if let descriptor = base.fontDescriptor.withSymbolicTraits([.traitBold, .traitItalic]) {
          return UIFont(descriptor: descriptor, size: size)
        }
        return UIFont.boldSystemFont(ofSize: size)
      }
      if bold { return UIFont.boldSystemFont(ofSize: size) }
      if italic { return UIFont.italicSystemFont(ofSize: size) }
      return UIFont.systemFont(ofSize: size)
    #elseif canImport(AppKit)
      if code {
        return NSFont.monospacedSystemFont(ofSize: size, weight: bold ? .bold : .regular)
      }
      var font = bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size)
      if italic {
        font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
      }
      return font
    #endif
  }

  static func baseLineHeight(for font: PostTextPlatformFont) -> CGFloat {
    #if canImport(UIKit)
      return font.lineHeight
    #elseif canImport(AppKit)
      return font.ascender - font.descender + font.leading
    #endif
  }

  /// Builds the TextKit `NSAttributedString` with unified font, line spacing, per-paragraph BiDi
  /// writing direction & alignment, inline intents, and optional `.link` attributes (enabled for
  /// `UITextView` selection/interaction, disabled for direct `NSLayoutManager` drawing so links
  /// stay un-underlined in the reading accent color).
  static func makeNSAttributedString(
    plainText: String,
    runs: [PostTextStyleRun],
    fontSize: CGFloat,
    lineSpacing: CGFloat,
    defaultRightToLeft: Bool,
    inkColor: PostTextPlatformColor,
    linkColor: PostTextPlatformColor,
    includeLinkAttribute: Bool
  ) -> (attributed: NSMutableAttributedString, paragraphs: [ParagraphDirectionSpan]) {
    let baseFont = systemFont(size: fontSize)
    let lineHeight = baseLineHeight(for: baseFont)
    let attributed = NSMutableAttributedString(
      string: plainText,
      attributes: [
        .font: baseFont,
        .foregroundColor: inkColor,
      ])
    let utf16Count = (plainText as NSString).length
    let paragraphs = ParagraphDirection.paragraphs(in: plainText)
    if paragraphs.isEmpty, utf16Count > 0 {
      let style = makeParagraphStyle(
        lineHeight: lineHeight, lineSpacing: lineSpacing, rightToLeft: defaultRightToLeft)
      attributed.addAttribute(
        .paragraphStyle, value: style, range: NSRange(location: 0, length: utf16Count))
    } else {
      let ltrStyle = makeParagraphStyle(
        lineHeight: lineHeight, lineSpacing: lineSpacing, rightToLeft: false)
      let rtlStyle = makeParagraphStyle(
        lineHeight: lineHeight, lineSpacing: lineSpacing, rightToLeft: true)
      for span in paragraphs {
        let range = NSRange(location: span.utf16Range.start, length: span.utf16Range.length)
        guard range.location >= 0, range.upperBound <= utf16Count, range.length > 0 else {
          continue
        }
        let isRTL =
          span.direction == .rightToLeft || (span.direction == .natural && defaultRightToLeft)
        attributed.addAttribute(.paragraphStyle, value: isRTL ? rtlStyle : ltrStyle, range: range)
      }
    }

    for run in runs {
      let range = NSRange(location: run.utf16Location, length: run.utf16Length)
      guard range.location >= 0, range.upperBound <= utf16Count, range.length > 0 else { continue }
      if run.bold || run.italic || run.code {
        let font = systemFont(
          size: fontSize, bold: run.bold, italic: run.italic, code: run.code)
        attributed.addAttribute(.font, value: font, range: range)
      }
      if run.strikethrough {
        attributed.addAttribute(
          .strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range)
      }
      if let url = run.link {
        attributed.addAttribute(.foregroundColor, value: linkColor, range: range)
        if includeLinkAttribute {
          attributed.addAttribute(.link, value: url, range: range)
        }
      }
    }
    return (attributed, paragraphs)
  }

  private static func makeParagraphStyle(
    lineHeight: CGFloat, lineSpacing: CGFloat, rightToLeft: Bool
  ) -> NSParagraphStyle {
    let style = NSMutableParagraphStyle()
    // Pin line height to the base system font so CJK (>=20pt SF Pro Display fallback) and
    // Arabic (Geeza Pro fallback) match SwiftUI Text's uniform per-size line rhythm.
    style.minimumLineHeight = lineHeight
    style.maximumLineHeight = lineHeight
    style.lineSpacing = lineSpacing
    style.lineBreakMode = .byWordWrapping
    style.baseWritingDirection = rightToLeft ? .rightToLeft : .leftToRight
    style.alignment = rightToLeft ? .right : .left
    return style
  }
}

/// Single-pass TextKit body layout result. Holds immutable geometry for sizing, truncation,
/// "Show more" placement, and link hit-testing, plus the laid-out TextKit storage/layoutManager
/// for zero-relayout CoreGraphics drawing into both live cells and `ImageRenderer`.
@MainActor final class PostTextLayout {
  let width: CGFloat
  let fontSize: CGFloat
  let lineSpacing: CGFloat
  let plainText: String
  let lines: [PostTextLineMetrics]
  let totalLaidOutLines: Int
  let isTruncated: Bool
  let height: CGFloat
  let tailPlacement: PostTextTailPlacement?
  let links: [PostTextLinkTarget]
  let defaultRightToLeft: Bool

  private let textStorage: NSTextStorage
  private let layoutManager: NSLayoutManager
  private let textContainer: NSTextContainer
  private let baseFont: PostTextPlatformFont
  private let linkRanges: [(range: NSRange, url: URL)]
  private var appliedInkCGColor: CGColor?
  private var appliedLinkCGColor: CGColor?

  init(
    key: PostTextLayoutKey
  ) {
    self.width = key.width
    self.fontSize = key.fontSize
    self.lineSpacing = key.lineSpacing
    self.plainText = key.plainText
    self.defaultRightToLeft = key.defaultRightToLeft
    let baseFont = PostTextAttributedStringBuilder.systemFont(size: key.fontSize)
    self.baseFont = baseFont

    let initialInk: PostTextPlatformColor
    let initialLink: PostTextPlatformColor
    #if canImport(UIKit)
      initialInk = .label
      initialLink = .tintColor
    #elseif canImport(AppKit)
      initialInk = .labelColor
      initialLink = .controlAccentColor
    #endif

    let (attributed, paragraphs) = PostTextAttributedStringBuilder.makeNSAttributedString(
      plainText: key.plainText,
      runs: key.runs,
      fontSize: key.fontSize,
      lineSpacing: key.lineSpacing,
      defaultRightToLeft: key.defaultRightToLeft,
      inkColor: initialInk,
      linkColor: initialLink,
      includeLinkAttribute: false)

    let storage = NSTextStorage(attributedString: attributed)
    let manager = NSLayoutManager()
    manager.usesFontLeading = false
    let container = NSTextContainer(
      size: CGSize(width: key.width, height: .greatestFiniteMagnitude))
    container.lineFragmentPadding = 0
    container.lineBreakMode = .byWordWrapping
    container.maximumNumberOfLines = key.lineLimit.map { max(1, $0) + 1 } ?? 0
    manager.addTextContainer(container)
    storage.addLayoutManager(manager)

    self.textStorage = storage
    self.layoutManager = manager
    self.textContainer = container
    self.appliedInkCGColor = initialInk.cgColor
    self.appliedLinkCGColor = initialLink.cgColor
    self.linkRanges = key.runs.compactMap { run in
      guard let url = run.link else { return nil }
      return (NSRange(location: run.utf16Location, length: run.utf16Length), url)
    }

    guard !key.plainText.isEmpty else {
      self.lines = []
      self.totalLaidOutLines = 0
      self.isTruncated = false
      self.height = 0
      self.tailPlacement = nil
      self.links = []
      return
    }

    manager.ensureLayout(for: container)
    let laidOutGlyphs = manager.glyphRange(for: container)
    let totalGlyphs = manager.numberOfGlyphs

    var rawLines:
      [(
        rect: CGRect, usedRect: CGRect, glyphRange: NSRange, charRange: NSRange,
        baselineY: CGFloat
      )] = []
    if laidOutGlyphs.length > 0 {
      unsafe manager.enumerateLineFragments(forGlyphRange: laidOutGlyphs) {
        rect, usedRect, _, glyphRange, _ in
        let charRange = unsafe manager.characterRange(
          forGlyphRange: glyphRange, actualGlyphRange: nil)
        let baselineOffset = manager.location(forGlyphAt: glyphRange.location).y
        rawLines.append((rect, usedRect, glyphRange, charRange, rect.minY + baselineOffset))
      }
    }

    let totalLaidOut = rawLines.count
    let effectiveLimit = key.lineLimit.map { max(1, $0) }
    let truncated: Bool
    let visibleCount: Int
    if let limit = effectiveLimit {
      truncated = totalLaidOut > limit || laidOutGlyphs.upperBound < totalGlyphs
      visibleCount = min(totalLaidOut, limit)
    } else {
      truncated = false
      visibleCount = totalLaidOut
    }

    func paragraphIsRTL(at utf16Location: Int) -> Bool {
      for span in paragraphs {
        if utf16Location >= span.utf16Range.start && utf16Location < span.utf16Range.end {
          return span.direction == .rightToLeft
            || (span.direction == .natural && key.defaultRightToLeft)
        }
      }
      return key.defaultRightToLeft
    }

    var builtLines: [PostTextLineMetrics] = []
    builtLines.reserveCapacity(visibleCount)
    for idx in 0..<visibleCount {
      let item = rawLines[idx]
      let hasFollowingLine =
        (idx + 1 < totalLaidOut) || (laidOutGlyphs.upperBound < totalGlyphs)
      let visualHeight =
        hasFollowingLine ? max(1, item.rect.height - key.lineSpacing) : max(1, item.rect.height)
      let isRTL = paragraphIsRTL(at: item.charRange.location)
      builtLines.append(
        PostTextLineMetrics(
          rect: item.rect,
          usedRect: item.usedRect,
          baselineY: item.baselineY,
          visualHeight: visualHeight,
          glyphLocation: item.glyphRange.location,
          glyphLength: item.glyphRange.length,
          charLocation: item.charRange.location,
          charLength: item.charRange.length,
          rightToLeft: isRTL))
    }

    self.lines = builtLines
    self.totalLaidOutLines = totalLaidOut
    self.isTruncated = truncated

    if let last = builtLines.last {
      self.height = ceil(last.rect.minY + last.visualHeight)
    } else {
      self.height = 0
    }

    // Resolve tail placement and kept last-line glyph ranges when truncated.
    var resolvedTail: PostTextTailPlacement? = nil
    var keptLastLineCharRanges: [NSRange]? = nil
    if truncated, let metrics = key.tailMetrics, let last = builtLines.last {
      let result = Self.resolveTailPlacement(
        plainText: key.plainText,
        lastLine: last,
        width: key.width,
        metrics: metrics,
        layoutManager: manager,
        textContainer: container)
      resolvedTail = result.placement
      keptLastLineCharRanges = result.keptCharRanges
    }
    self.tailPlacement = resolvedTail

    // Compute visible clickable link rects (excluding truncated portion on the last line).
    if let last = builtLines.last, !self.linkRanges.isEmpty {
      let visiblePrefixCharEnd: Int
      let activeLastLineCharRanges: [NSRange]
      if let keptLastLineCharRanges {
        visiblePrefixCharEnd = last.charLocation
        activeLastLineCharRanges = keptLastLineCharRanges
      } else {
        visiblePrefixCharEnd = last.charLocation + last.charLength
        activeLastLineCharRanges = []
      }
      self.links = Self.computeLinkTargets(
        plainText: key.plainText,
        linkRanges: self.linkRanges,
        visiblePrefixCharEnd: visiblePrefixCharEnd,
        keptLastLineCharRanges: activeLastLineCharRanges,
        layoutManager: manager,
        textContainer: container)
    } else {
      self.links = []
    }
  }

  /// Returns the URL of the clickable link containing `point`, or `nil` if `point` is on
  /// non-link text or empty space.
  func link(at point: CGPoint) -> URL? {
    linkTarget(at: point)?.url
  }

  func linkTarget(at point: CGPoint) -> PostTextLinkTarget? {
    guard !links.isEmpty else { return nil }
    // Exclude points inside the "Show more" link area on the last line so the expand button wins.
    if let tail = tailPlacement {
      let lastLineBand = CGRect(
        x: tail.tail.link - 2,
        y: tail.lastLineRect.minY - 6,
        width: max(44, width - tail.tail.link + 2),
        height: tail.lastLineRect.height + 12)
      if lastLineBand.contains(point) { return nil }
    }
    for target in links {
      for rect in target.rects where rect.contains(point) {
        return target
      }
    }
    for target in links {
      for rect in target.rects where rect.insetBy(dx: -2, dy: -3).contains(point) {
        return target
      }
    }
    return nil
  }

  /// Draws the laid-out text into a flipped (top-left origin) CoreGraphics context using the
  /// supplied ink and link colors. Re-tints in place only when colors change, without re-layout.
  func draw(
    in cgContext: CGContext,
    inkColor: PostTextPlatformColor,
    linkColor: PostTextPlatformColor
  ) {
    guard !lines.isEmpty else { return }
    let inkCG = inkColor.cgColor
    let linkCG = linkColor.cgColor
    if appliedInkCGColor != inkCG || appliedLinkCGColor != linkCG {
      textStorage.beginEditing()
      let fullRange = NSRange(location: 0, length: textStorage.length)
      textStorage.addAttribute(.foregroundColor, value: inkColor, range: fullRange)
      for item in linkRanges where item.range.upperBound <= textStorage.length {
        textStorage.addAttribute(.foregroundColor, value: linkColor, range: item.range)
      }
      textStorage.endEditing()
      appliedInkCGColor = inkCG
      appliedLinkCGColor = linkCG
    }

    #if canImport(UIKit)
      UIGraphicsPushContext(cgContext)
      defer { UIGraphicsPopContext() }
    #elseif canImport(AppKit)
      let nsContext = NSGraphicsContext(cgContext: cgContext, flipped: true)
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = nsContext
      defer { NSGraphicsContext.restoreGraphicsState() }
    #endif

    if let tail = tailPlacement, let ellipsisX = tail.tail.ellipsis {
      if lines.count > 1 {
        let prev = lines[lines.count - 2]
        let prefixRange = NSRange(location: 0, length: prev.glyphLocation + prev.glyphLength)
        if prefixRange.length > 0 {
          layoutManager.drawGlyphs(forGlyphRange: prefixRange, at: .zero)
        }
      }
      for kept in tail.keptLastLineGlyphRanges where kept.length > 0 {
        layoutManager.drawGlyphs(forGlyphRange: kept, at: .zero)
      }
      let markY = tail.ellipsisBaselineY - baseFont.ascender
      (PostBodyTail.mark as NSString).draw(
        at: CGPoint(x: ellipsisX, y: markY),
        withAttributes: [.font: baseFont, .foregroundColor: inkColor])
    } else if let last = lines.last {
      let fullVisible = NSRange(location: 0, length: last.glyphLocation + last.glyphLength)
      if fullVisible.length > 0 {
        layoutManager.drawGlyphs(forGlyphRange: fullVisible, at: .zero)
      }
    }
  }

  private struct ClusterBox {
    let charRange: NSRange
    let glyphRange: NSRange
    let xRange: ClosedRange<CGFloat>
    let isWhitespace: Bool
  }

  private static func resolveTailPlacement(
    plainText: String,
    lastLine: PostTextLineMetrics,
    width: CGFloat,
    metrics: PostBodyTail.Metrics,
    layoutManager: NSLayoutManager,
    textContainer: NSTextContainer
  ) -> (placement: PostTextTailPlacement, keptCharRanges: [NSRange]?) {
    let ns = plainText as NSString
    let totalLen = ns.length
    var end = min(totalLen, lastLine.charLocation + lastLine.charLength)
    let start = min(end, lastLine.charLocation)
    // Trim trailing newline characters from the last line's character range before measuring clusters.
    while end > start {
      let code = ns.character(at: end - 1)
      if code == 0x0A || code == 0x0D || code == 0x2029 {
        end -= 1
      } else {
        break
      }
    }

    var clusters: [ClusterBox] = []
    var cursor = start
    while cursor < end {
      let composed = ns.rangeOfComposedCharacterSequence(at: cursor)
      let clampedEnd = min(end, composed.upperBound)
      let cRange = NSRange(
        location: composed.location, length: max(0, clampedEnd - composed.location))
      cursor = max(cursor + 1, clampedEnd)
      guard cRange.length > 0 else { continue }
      let gRange = unsafe layoutManager.glyphRange(
        forCharacterRange: cRange, actualCharacterRange: nil)
      guard gRange.length > 0 else { continue }
      let rect = layoutManager.boundingRect(forGlyphRange: gRange, in: textContainer)
      let substr = ns.substring(with: cRange)
      let isWS = substr.allSatisfy(\.isWhitespace)
      clusters.append(
        ClusterBox(
          charRange: cRange,
          glyphRange: gRange,
          xRange: min(rect.minX, rect.maxX)...max(rect.minX, rect.maxX),
          isWhitespace: isWS))
    }

    // Trim trailing whitespace clusters for line extent calculation so "Show more" sits cleanly.
    var visibleClusters = clusters
    while let lastCluster = visibleClusters.last, lastCluster.isWhitespace {
      visibleClusters.removeLast()
    }

    let lineSpan: ClosedRange<CGFloat>
    if let minX = visibleClusters.map(\.xRange.lowerBound).min(),
      let maxX = visibleClusters.map(\.xRange.upperBound).max()
    {
      lineSpan = minX...maxX
    } else {
      lineSpan = lastLine.rightToLeft ? width...width : 0...0
    }

    let tail = PostBodyTail.resolve(
      line: lineSpan,
      glyphs: visibleClusters.map(\.xRange),
      bounds: 0...width,
      metrics: metrics,
      rightToLeft: lastLine.rightToLeft)

    let lastLineMidY = lastLine.rect.minY + lastLine.visualHeight / 2.0
    let lastLineVisualRect = CGRect(
      x: lastLine.rect.minX, y: lastLine.rect.minY,
      width: width, height: lastLine.visualHeight)

    guard let cut = tail.cut else {
      let fullLast = NSRange(location: lastLine.glyphLocation, length: lastLine.glyphLength)
      return (
        PostTextTailPlacement(
          tail: tail,
          ellipsisBaselineY: lastLine.baselineY,
          lastLineMidY: lastLineMidY,
          lastLineRect: lastLineVisualRect,
          keptLastLineGlyphRanges: fullLast.length > 0 ? [fullLast] : []),
        nil
      )
    }

    var kept = clusters.filter {
      PostBodyTail.keeps($0.xRange, cut: cut, rightToLeft: lastLine.rightToLeft)
    }
    while let trailing = kept.last, trailing.isWhitespace {
      kept.removeLast()
    }
    let keptGlyphs = mergeRanges(kept.map(\.glyphRange))
    let keptChars = mergeRanges(kept.map(\.charRange))
    return (
      PostTextTailPlacement(
        tail: tail,
        ellipsisBaselineY: lastLine.baselineY,
        lastLineMidY: lastLineMidY,
        lastLineRect: lastLineVisualRect,
        keptLastLineGlyphRanges: keptGlyphs),
      keptChars
    )
  }

  private static func mergeRanges(_ ranges: [NSRange]) -> [NSRange] {
    let valid = ranges.filter { $0.length > 0 }.sorted { $0.location < $1.location }
    guard !valid.isEmpty else { return [] }
    var merged: [NSRange] = [valid[0]]
    for next in valid.dropFirst() {
      let lastIndex = merged.count - 1
      let current = merged[lastIndex]
      if next.location <= current.upperBound {
        let upper = max(current.upperBound, next.upperBound)
        merged[lastIndex] = NSRange(location: current.location, length: upper - current.location)
      } else {
        merged.append(next)
      }
    }
    return merged
  }

  private static func computeLinkTargets(
    plainText: String,
    linkRanges: [(range: NSRange, url: URL)],
    visiblePrefixCharEnd: Int,
    keptLastLineCharRanges: [NSRange],
    layoutManager: NSLayoutManager,
    textContainer: NSTextContainer
  ) -> [PostTextLinkTarget] {
    let ns = plainText as NSString
    var targets: [PostTextLinkTarget] = []
    targets.reserveCapacity(linkRanges.count)

    for (rawRange, url) in linkRanges {
      var visibleSlices: [NSRange] = []
      if rawRange.location < visiblePrefixCharEnd {
        let clampedEnd = min(rawRange.upperBound, visiblePrefixCharEnd)
        if clampedEnd > rawRange.location {
          visibleSlices.append(
            NSRange(location: rawRange.location, length: clampedEnd - rawRange.location))
        }
      }
      for kept in keptLastLineCharRanges {
        let inter = NSIntersectionRange(rawRange, kept)
        if inter.length > 0 { visibleSlices.append(inter) }
      }
      let mergedSlices = mergeRanges(visibleSlices)
      guard !mergedSlices.isEmpty else { continue }

      var rects: [CGRect] = []
      for slice in mergedSlices {
        let gRange = unsafe layoutManager.glyphRange(
          forCharacterRange: slice, actualCharacterRange: nil)
        guard gRange.length > 0 else { continue }
        unsafe layoutManager.enumerateEnclosingRects(
          forGlyphRange: gRange,
          withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
          in: textContainer
        ) { rect, _ in
          if rect.width > 0, rect.height > 0 {
            rects.append(rect)
          }
        }
      }
      guard !rects.isEmpty else { continue }
      let displayText =
        rawRange.upperBound <= ns.length ? ns.substring(with: rawRange) : url.absoluteString
      targets.append(
        PostTextLinkTarget(
          url: url,
          utf16Location: rawRange.location,
          utf16Length: rawRange.length,
          rects: rects,
          displayText: displayText))
    }
    return targets
  }
}
