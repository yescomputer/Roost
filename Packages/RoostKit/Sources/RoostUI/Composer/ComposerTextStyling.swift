#if canImport(UIKit)
  import Foundation
  import RoostText
  import UIKit

  nonisolated struct ComposerTextStylePlan: Sendable, Equatable {
    var utf16Length: Int
    let hasRightToLeft: Bool
    var paragraphs: [ParagraphDirectionSpan]
    let hasEntityMarker: Bool
    let entityRanges: [TextOffsets]
  }

  /// Pure text analysis and ground-truth diff application for `ComposerTextEditor`.
  /// Short drafts (`<= 4096` UTF-8 bytes) stay synchronous; longer drafts prepare paragraphs and
  /// entities on `@concurrent` and apply only changed attribute ranges back to `NSTextStorage`.
  nonisolated enum ComposerTextStyling {
    static let asynchronousUTF8Threshold = ComposerTextCounting.synchronousByteLimit

    /// Every recognized link has `:`, and mentions, hashtags and cashtags their sign.
    static let entityMarkers: Set<Unicode.Scalar> = [":", "@", "＠", "#", "＃", "$", "＄"]

    /// Exact code-unit equality (distinct from `String.==` NFC canonical equivalence) so
    /// canonically equal strings with different UTF-16 ranges never reuse or misapply spans.
    static func sameCodeUnits(_ lhs: String, _ rhs: String) -> Bool {
      lhs.utf8.count == rhs.utf8.count && lhs.utf8.elementsEqual(rhs.utf8)
    }

    static func analyze(_ text: String) -> ComposerTextStylePlan {
      let hasRTL = ParagraphDirection.containsRightToLeft(text)
      let paragraphs = hasRTL ? ParagraphDirection.paragraphs(in: text) : []
      let hasEntityMarker = text.unicodeScalars.contains(where: entityMarkers.contains)
      let entityRanges: [TextOffsets]
      if hasEntityMarker {
        let document = TextDocument(rawText: text, textRevision: "editor", indexUnit: .utf16)
        entityRanges = TextRenderer.render(document).runs.compactMap { run in
          [.url, .mention, .hashtag, .cashtag].contains(run.kind) ? run.utf16Range : nil
        }
      } else {
        entityRanges = []
      }
      return ComposerTextStylePlan(
        utf16Length: text.utf16.count,
        hasRightToLeft: hasRTL,
        paragraphs: paragraphs,
        hasEntityMarker: hasEntityMarker,
        entityRanges: entityRanges)
    }

    static func defaultAnalyze(_ text: String) async throws -> ComposerTextStylePlan {
      try Task.checkCancellation()
      return analyze(text)
    }

    @concurrent
    static func prepareInBackground(
      text: String,
      using analyzer: @Sendable (String) async throws -> ComposerTextStylePlan = defaultAnalyze
    ) async throws -> ComposerTextStylePlan {
      try Task.checkCancellation()
      let plan = try await analyzer(text)
      try Task.checkCancellation()
      return plan
    }

    /// Returns the writing direction for a pure tail append when it is provably impossible for
    /// the appended scalars to create, alter, or invalidate any entity or paragraph direction.
    static func tailPlainAppendDirection(
      previousText: String,
      newText: String,
      previousPlan: ComposerTextStylePlan,
      appendedUTF16Count: Int
    ) -> ParagraphWritingDirection? {
      guard previousPlan.utf16Length > 0, appendedUTF16Count > 0, appendedUTF16Count <= 256 else {
        return nil
      }
      let utf16 = newText.utf16
      guard
        let split = utf16.index(
          utf16.endIndex, offsetBy: -appendedUTF16Count, limitedBy: utf16.startIndex),
        let scalarSplit = split.samePosition(in: newText.unicodeScalars)
      else { return nil }
      let appended = newText[scalarSplit...]
      guard !appended.isEmpty,
        newText.utf8.count == previousText.utf8.count + appended.utf8.count
      else { return nil }

      if let previousLast = previousText.unicodeScalars.last, previousLast.value == 0x200D {
        return nil
      }
      guard let firstAppended = appended.unicodeScalars.first,
        !isBoundarySensitiveLeadingScalar(firstAppended)
      else { return nil }

      if appended.unicodeScalars.contains(where: entityMarkers.contains) { return nil }

      if previousPlan.hasEntityMarker && !isASCIIWhitespace(firstAppended) {
        var inspected = 0
        for scalar in previousText.unicodeScalars.reversed() {
          if isASCIIWhitespace(scalar) { break }
          if entityMarkers.contains(scalar) { return nil }
          inspected += 1
          if inspected >= 256 { return nil }
        }
      }

      if !previousPlan.hasRightToLeft {
        guard !ParagraphDirection.containsRightToLeft(String(appended)) else { return nil }
        return .natural
      }
      guard !appended.unicodeScalars.contains(where: isParagraphSeparator),
        let previousLast = previousText.unicodeScalars.last,
        !isParagraphSeparator(previousLast),
        let lastDirection = previousPlan.paragraphs.last?.direction,
        lastDirection != .natural
      else { return nil }
      return lastDirection
    }

    @MainActor
    static func paragraphStyle(
      direction: ParagraphWritingDirection, spacing: CGFloat
    ) -> NSParagraphStyle {
      let style = NSMutableParagraphStyle()
      style.lineSpacing = spacing
      switch direction {
      case .rightToLeft: style.baseWritingDirection = .rightToLeft
      case .leftToRight: style.baseWritingDirection = .leftToRight
      case .natural: style.baseWritingDirection = .natural
      }
      return style
    }

    @MainActor
    static func baseAttributes(
      font: UIFont, spacing: CGFloat, direction: ParagraphWritingDirection = .natural
    ) -> [NSAttributedString.Key: Any] {
      [
        .font: font,
        .foregroundColor: UIColor.label,
        .paragraphStyle: paragraphStyle(direction: direction, spacing: spacing),
      ]
    }

    /// Intersect the existing attributed runs with the ordered paragraph and entity
    /// ranges. Finish the read before applying any changes to the text storage.
    @MainActor
    static func applyPlanDifferentially(
      _ plan: ComposerTextStylePlan,
      to storage: NSTextStorage,
      font: UIFont,
      tint: UIColor,
      spacing: CGFloat,
      plainTailStart: Int? = nil
    ) -> Bool {
      let length = storage.length
      guard length == plan.utf16Length, length > 0 else { return false }
      let styles = ParagraphStyleSet(spacing: spacing)
      // A verified plain append extends only the last paragraph and adds no entity.
      // Start there without traversing the existing ranges or changing their attributes.
      var location = plainTailStart ?? 0
      var paragraph = plainTailStart == nil ? 0 : max(0, plan.paragraphs.count - 1)
      var entity = plainTailStart == nil ? 0 : plan.entityRanges.count
      var layoutChanged = false
      var changes: [(NSRange, NSAttributedString.Key, Any)] = []
      while location < length {
        var range = NSRange()
        // Foundation sets the effective range in a local value for this synchronous read.
        let attributes = unsafe storage.attributes(at: location, effectiveRange: &range)
        let end = NSMaxRange(range)
        let currentFont = attributes[.font] as? UIFont
        let currentStyle = attributes[.paragraphStyle] as? NSParagraphStyle
        let currentColor = attributes[.foregroundColor] as? UIColor

        if currentFont != font {
          let rest = NSRange(location: location, length: end - location)
          changes.append((rest, .font, font))
          layoutChanged = true
        }
        var start = location
        while start < end {
          // Paragraph spans cover the whole input when any RTL text was found.
          while paragraph < plan.paragraphs.count,
            plan.paragraphs[paragraph].utf16Range.end <= start
          { paragraph += 1 }
          let span = paragraph < plan.paragraphs.count ? plan.paragraphs[paragraph] : nil
          let desired = styles.style(for: span?.direction ?? .natural)
          let limit = min(end, span?.utf16Range.end ?? end)
          if currentStyle != desired {
            changes.append(
              (NSRange(location: start, length: limit - start), .paragraphStyle, desired))
            layoutChanged = true
          }
          start = limit
        }

        while location < end {
          while entity < plan.entityRanges.count, plan.entityRanges[entity].end <= location {
            entity += 1
          }
          let next = entity < plan.entityRanges.count ? plan.entityRanges[entity] : nil
          let inside = next.map { $0.start <= location } ?? false
          let color = inside ? tint : UIColor.label
          let boundary = inside ? next?.end : next?.start
          let limit = min(end, boundary ?? end)
          if currentColor != color {
            changes.append(
              (NSRange(location: location, length: limit - location), .foregroundColor, color))
          }
          location = limit
        }
      }
      guard !changes.isEmpty else { return false }
      storage.beginEditing()
      for (range, key, value) in changes {
        storage.addAttribute(key, value: value, range: range)
      }
      storage.endEditing()
      return layoutChanged
    }

    @MainActor
    private struct ParagraphStyleSet {
      let natural: NSParagraphStyle
      let leftToRight: NSParagraphStyle
      let rightToLeft: NSParagraphStyle

      init(spacing: CGFloat) {
        natural = ComposerTextStyling.paragraphStyle(direction: .natural, spacing: spacing)
        leftToRight = ComposerTextStyling.paragraphStyle(direction: .leftToRight, spacing: spacing)
        rightToLeft = ComposerTextStyling.paragraphStyle(direction: .rightToLeft, spacing: spacing)
      }

      func style(for direction: ParagraphWritingDirection) -> NSParagraphStyle {
        switch direction {
        case .natural: natural
        case .leftToRight: leftToRight
        case .rightToLeft: rightToLeft
        }
      }
    }

    private static func isBoundarySensitiveLeadingScalar(_ scalar: Unicode.Scalar) -> Bool {
      let category = scalar.properties.generalCategory
      if category == .nonspacingMark || category == .spacingMark || category == .enclosingMark {
        return true
      }
      switch scalar.value {
      case 0x200D,
        0xFE00...0xFE0F,
        0xE0100...0xE01EF,
        0x1F1E6...0x1F1FF,
        0x1F3FB...0x1F3FF,
        0xE0020...0xE007F:
        return true
      default:
        return false
      }
    }

    private static func isParagraphSeparator(_ scalar: Unicode.Scalar) -> Bool {
      scalar.value == 0x0A || scalar.value == 0x0D || scalar.value == 0x2029
    }

    private static func isASCIIWhitespace(_ scalar: Unicode.Scalar) -> Bool {
      scalar.value == 0x20 || scalar.value == 0x09 || scalar.value == 0x0A || scalar.value == 0x0D
    }
  }

  /// The caret's and the editor's latest frames. Not observed: they change with every caret
  /// move and scroll, and matter only while suggestions are placed beside the caret.
  @MainActor final class ComposerCaretTracking {
    enum Measurement: Equatable {
      case pending
      case resolved(CGRect?)
    }
    var measurement: Measurement = .pending
    var editorFrameInViewport: CGRect = .zero
    private(set) var trackingActive = false
    private(set) var trackingToken: UInt64 = 0

    @discardableResult
    func setTracking(_ active: Bool) -> UInt64 {
      if trackingActive != active {
        trackingActive = active
        measurement = .pending
        if active { trackingToken &+= 1 }
      }
      return active ? trackingToken : 0
    }

    func updateCaretRect(_ rect: CGRect?, token: UInt64? = nil) -> Bool {
      guard trackingActive else { return false }
      if let token, token != trackingToken { return false }
      if case .resolved(let previous) = measurement, Self.rectsClose(previous, rect) {
        return false
      }
      measurement = .resolved(rect)
      return true
    }

    func updateEditorFrame(_ frame: CGRect) -> Bool {
      let changed = !Self.rectsClose(editorFrameInViewport, frame)
      editorFrameInViewport = frame
      return trackingActive && changed
    }

    static func rectsClose(_ lhs: CGRect?, _ rhs: CGRect?) -> Bool {
      switch (lhs, rhs) {
      case (nil, nil): true
      case (let a?, let b?):
        abs(a.minX - b.minX) <= 0.5 && abs(a.minY - b.minY) <= 0.5
          && abs(a.width - b.width) <= 0.5 && abs(a.height - b.height) <= 0.5
      default: false
      }
    }
  }
#endif
