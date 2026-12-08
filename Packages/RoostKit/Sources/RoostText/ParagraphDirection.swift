/// Base writing direction inferred from strong Unicode directional characters in a paragraph.
public enum ParagraphWritingDirection: String, Sendable, Equatable, Codable {
  case natural
  case leftToRight
  case rightToLeft
}

/// One paragraph's UTF-16 span and inferred writing direction.
public struct ParagraphDirectionSpan: Sendable, Equatable {
  public let utf16Range: TextOffsets
  public let direction: ParagraphWritingDirection

  public init(utf16Range: TextOffsets, direction: ParagraphWritingDirection) {
    self.utf16Range = utf16Range
    self.direction = direction
  }
}

/// First-strong Unicode BiDi paragraph direction detector (UAX #9 P2/P3 simplified for UI layout).
/// Skips explicit directional isolate spans (`U+2066`–`U+2068` through matching `U+2069`).
public enum ParagraphDirection {
  public static func detect(for paragraph: String) -> ParagraphWritingDirection {
    detect(for: paragraph[...])
  }

  public static func detect(for paragraph: Substring) -> ParagraphWritingDirection {
    var isolateDepth = 0
    for scalar in paragraph.unicodeScalars {
      switch scalar.value {
      case 0x2066, 0x2067, 0x2068:
        isolateDepth += 1
        continue
      case 0x2069:
        if isolateDepth > 0 { isolateDepth -= 1 }
        continue
      default:
        break
      }
      if isolateDepth > 0 { continue }
      if isStrongRTL(scalar) { return .rightToLeft }
      if isStrongLTR(scalar) { return .leftToRight }
    }
    return .natural
  }

  /// Dominant writing direction of the first paragraph that contains a strong directional scalar.
  public static func dominant(in text: String) -> ParagraphWritingDirection {
    for span in paragraphs(in: text) where span.direction != .natural {
      return span.direction
    }
    return .natural
  }

  /// Whether any scalar of `text` is a strong right-to-left letter. Without one, no paragraph
  /// can be detected as right to left.
  public static func containsRightToLeft(_ text: String) -> Bool {
    text.unicodeScalars.contains(where: isStrongRTL)
  }

  /// `dominant(in:)` without splitting the text into paragraphs: the first strong scalar outside
  /// an isolate. A paragraph separator closes every open isolate, as a new paragraph would.
  public static func firstStrong(in scalars: some Sequence<Unicode.Scalar>)
    -> ParagraphWritingDirection
  {
    var isolateDepth = 0
    for scalar in scalars {
      switch scalar.value {
      case 0x0A, 0x0D, 0x2029:
        isolateDepth = 0
        continue
      case 0x2066, 0x2067, 0x2068:
        isolateDepth += 1
        continue
      case 0x2069:
        if isolateDepth > 0 { isolateDepth -= 1 }
        continue
      default:
        break
      }
      if isolateDepth > 0 { continue }
      if isStrongRTL(scalar) { return .rightToLeft }
      if isStrongLTR(scalar) { return .leftToRight }
    }
    return .natural
  }

  /// Splits `text` into paragraphs on LF (`\n`), CRLF (`\r\n`), or Unicode Paragraph Separator
  /// (`U+2029`), returning non-overlapping UTF-16 ranges covering the entire string.
  public static func paragraphs(in text: String) -> [ParagraphDirectionSpan] {
    guard !text.isEmpty else { return [] }
    var spans: [ParagraphDirectionSpan] = []
    var paragraphStartIndex = text.startIndex
    var paragraphStartUTF16 = 0
    var currentUTF16 = 0
    var index = text.startIndex

    while index < text.endIndex {
      let character = text[index]
      let charUTF16Count = character.utf16.count
      let nextIndex = text.index(after: index)
      let isSeparator =
        character == "\n" || character == "\r\n" || character == "\r" || character == "\u{2029}"
      currentUTF16 += charUTF16Count
      if isSeparator {
        let contentSlice = text[paragraphStartIndex..<index]
        spans.append(
          ParagraphDirectionSpan(
            utf16Range: TextOffsets(paragraphStartUTF16, currentUTF16),
            direction: detect(for: contentSlice)))
        paragraphStartIndex = nextIndex
        paragraphStartUTF16 = currentUTF16
      }
      index = nextIndex
    }

    if paragraphStartIndex < text.endIndex {
      let contentSlice = text[paragraphStartIndex..<text.endIndex]
      spans.append(
        ParagraphDirectionSpan(
          utf16Range: TextOffsets(paragraphStartUTF16, currentUTF16),
          direction: detect(for: contentSlice)))
    }
    return spans
  }

  private static func isStrongRTL(_ scalar: UnicodeScalar) -> Bool {
    let v = scalar.value
    switch v {
    case 0x0590...0x05FF,  // Hebrew
      0x0600...0x06FF,  // Arabic (includes ALM U+061C)
      0x0700...0x074F,  // Syriac
      0x0750...0x077F,  // Arabic Supplement
      0x0780...0x07BF,  // Thaana
      0x07C0...0x07FF,  // NKo
      0x0800...0x083F,  // Samaritan
      0x0840...0x085F,  // Mandaic
      0x0860...0x086F,  // Syriac Supplement
      0x0870...0x089F,  // Arabic Extended-B
      0x08A0...0x08FF,  // Arabic Extended-A
      0x200F,  // RIGHT-TO-LEFT MARK
      0xFB1D...0xFB4F,  // Hebrew Presentation Forms
      0xFB50...0xFDFF,  // Arabic Presentation Forms-A
      0xFE70...0xFEFC,  // Arabic Presentation Forms-B (excludes U+FEFF BOM)
      0x10800...0x10FFF,  // Ancient RTL scripts
      0x1E800...0x1EFFF:  // Modern RTL scripts (Adlam, etc.)
      let category = scalar.properties.generalCategory
      if category == .nonspacingMark || category == .enclosingMark { return false }
      // Exclude weak/neutral scalars inside RTL blocks (AN, EN, ET, CS, ES, ON, BN).
      switch v {
      case 0x0600...0x0607, 0x0609...0x060A, 0x060C, 0x060E...0x060F,
        0x0660...0x066C, 0x06DD, 0x06DE, 0x06E9, 0x06F0...0x06F9,
        0x07F6...0x07F9, 0x0890...0x0891, 0x08E2,
        0xFB29, 0xFBC3...0xFBD2, 0xFD3E...0xFD4F, 0xFD90...0xFD91,
        0xFDC8...0xFDEF, 0xFDFD...0xFDFF:
        return false
      default:
        return true
      }
    default:
      return false
    }
  }

  private static func isStrongLTR(_ scalar: UnicodeScalar) -> Bool {
    let v = scalar.value
    switch v {
    case 0x0041...0x005A,  // Basic Latin uppercase
      0x0061...0x007A,  // Basic Latin lowercase
      0x00C0...0x00D6, 0x00D8...0x00F6, 0x00F8...0x02AF,  // Latin Extended / IPA
      0x0370...0x052F,  // Greek, Cyrillic
      0x0531...0x0587,  // Armenian
      0x0900...0x1FFF,  // Indic, Thai, Tibetan, Georgian, Hangul Jamo, Latin Extended Additional
      0x200E,  // LEFT-TO-RIGHT MARK
      0x3040...0x309F,  // Hiragana
      0x30A0...0x30FF,  // Katakana
      0x3400...0x4DBF,  // CJK Extension A
      0x4E00...0x9FFF,  // CJK Unified Ideographs
      0xAC00...0xD7AF,  // Hangul Syllables
      0xF900...0xFAFF,  // CJK Compatibility Ideographs
      0x20000...0x2FA1F:  // CJK Supplementary Ideographs
      return true
    default:
      return false
    }
  }
}
