import RoostText
import Testing

struct ParagraphDirectionTests {
  @Test func detectsFirstStrongDirectionalCharacterPerParagraph() {
    #expect(ParagraphDirection.detect(for: "Hello world") == .leftToRight)
    #expect(ParagraphDirection.detect(for: "中文段落测试") == .leftToRight)
    #expect(ParagraphDirection.detect(for: "مرحبا بالعالم") == .rightToLeft)
    #expect(ParagraphDirection.detect(for: "שלום עולם") == .rightToLeft)
    #expect(ParagraphDirection.detect(for: "12345 !!! 🎉") == .natural)
  }

  @Test func skipsDigitsPunctuationAndDirectionalIsolates() {
    #expect(ParagraphDirection.detect(for: "2026: مرحبا") == .rightToLeft)
    #expect(ParagraphDirection.detect(for: "١٢٣٤٥ مرحبا") == .rightToLeft)
    #expect(ParagraphDirection.detect(for: "١٢٣٤٥ Hello") == .leftToRight)
    // Leading LTR isolate is ignored when deciding the outer paragraph direction.
    #expect(ParagraphDirection.detect(for: "\u{2066}Hello\u{2069} مرحبا") == .rightToLeft)
    #expect(ParagraphDirection.detect(for: "\u{2067}مرحبا\u{2069} Hello") == .leftToRight)
    // Weak/neutral scalars inside RTL blocks (Arabic comma, BOM, percent, diacritics) are skipped.
    #expect(ParagraphDirection.detect(for: "،Hello") == .leftToRight)
    #expect(ParagraphDirection.detect(for: "\u{FEFF}Hello") == .leftToRight)
    #expect(ParagraphDirection.detect(for: "\u{066A}\u{064E}\u{05B8}Hello") == .leftToRight)
    // Strong RTL format/punctuation scalars (ALM U+061C, Arabic semicolon U+061B) remain RTL.
    #expect(ParagraphDirection.detect(for: "\u{061C}Hello") == .rightToLeft)
    #expect(ParagraphDirection.detect(for: "\u{061B}Hello") == .rightToLeft)
  }

  @Test func splitsMixedParagraphsWithExactUTF16Ranges() {
    let text = "Hello\nمرحبا\r\n12345\n中文"
    let spans = ParagraphDirection.paragraphs(in: text)
    #expect(spans.count == 4)
    #expect(spans.map(\.direction) == [.leftToRight, .rightToLeft, .natural, .leftToRight])
    #expect(spans.first?.utf16Range.start == 0)
    #expect(spans.last?.utf16Range.end == text.utf16.count)
    for pair in zip(spans, spans.dropFirst()) {
      #expect(pair.0.utf16Range.end == pair.1.utf16Range.start)
    }
  }

  @Test func dominantUsesFirstNonNaturalParagraph() {
    #expect(ParagraphDirection.dominant(in: "123\nمرحبا\nHello") == .rightToLeft)
    #expect(ParagraphDirection.dominant(in: "🎉\nHello\nمرحبا") == .leftToRight)
    #expect(ParagraphDirection.dominant(in: "123\n456") == .natural)
  }
}
