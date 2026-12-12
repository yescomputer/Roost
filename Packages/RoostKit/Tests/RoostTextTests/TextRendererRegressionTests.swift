import Foundation
import RoostText
import Testing

struct TextRendererRegressionTests {
  private func slice(_ range: TextOffsets, in text: String) -> String {
    (text as NSString).substring(with: NSRange(location: range.start, length: range.length))
  }

  private func utf16Range(_ needle: String, in text: String, last: Bool = false) -> TextOffsets {
    let range = (text as NSString).range(of: needle, options: last ? .backwards : [])
    return TextOffsets(range.location, range.location + range.length)
  }

  /// Linear specification oracle for boundary remapping against sorted, disjoint accepted edits.
  private func referenceRemap(
    _ position: Int, trailing: Bool, edits: [(range: TextOffsets, replacement: String)]
  ) -> Int {
    var delta = 0
    for edit in edits {
      if position <= edit.range.start { break }
      if position < edit.range.end {
        return edit.range.start + delta + (trailing ? edit.replacement.utf16.count : 0)
      }
      delta += edit.replacement.utf16.count - edit.range.length
    }
    return position + delta
  }

  @Test func styleSnappingAcrossShrinkingGrowingDeletingAndAdjacentEdits() {
    let rawText = "ab12345cd67890efGHij"
    let edits: [(range: TextOffsets, replacement: String)] = [
      (TextOffsets(2, 7), "X"),
      (TextOffsets(9, 14), ""),
      (TextOffsets(14, 16), "EFGH"),
      (TextOffsets(16, 18), ""),
    ]
    let displayEdits = edits.reversed().map {
      TextEdit(range: $0.range, replacement: $0.replacement, textRevision: "r")
    }
    // Intentionally out-of-order and nested ranges covering inside, spanning start/end,
    // touching boundaries, and deleted spans.
    let specs: [(TextOffsets, TextEntityKind)] = [
      (TextOffsets(17, 20), .italic),
      (TextOffsets(0, 20), .bold),
      (TextOffsets(11, 15), .strikethrough),
      (TextOffsets(10, 13), .bold),
      (TextOffsets(9, 14), .italic),
      (TextOffsets(8, 12), .bold),
      (TextOffsets(7, 9), .code),
      (TextOffsets(4, 8), .italic),
      (TextOffsets(3, 6), .code),
      (TextOffsets(1, 5), .bold),
      (TextOffsets(0, 2), .strikethrough),
    ]
    let entities = specs.map { TextEntity(range: $0.0, kind: $0.1, textRevision: "r") }
    let rendered = TextRenderer.render(
      TextDocument(
        rawText: rawText, textRevision: "r", indexUnit: .utf16, entities: entities,
        displayEdits: displayEdits),
      recognizeEntities: false)

    #expect(rendered.text == "abXcdEFGHij")
    #expect(rendered.issues.isEmpty)

    let expected = specs.enumerated().sorted {
      if $0.element.0.start != $1.element.0.start { return $0.element.0.start < $1.element.0.start }
      return $0.offset < $1.offset
    }.compactMap { _, spec -> TextRun? in
      let remapped = TextOffsets(
        referenceRemap(spec.0.start, trailing: false, edits: edits),
        referenceRemap(spec.0.end, trailing: true, edits: edits))
      guard remapped.length > 0 else { return nil }
      return TextRun(utf16Range: remapped, kind: spec.1, target: nil)
    }
    #expect(rendered.runs == expected)
    #expect(
      rendered.runs.map { slice($0.utf16Range, in: rendered.text) } == [
        "abXcdEFGHij", "ab", "bX", "X", "Xc", "cd", "d", "EFGH", "ij",
      ])
  }

  @Test func trailingMediaAndQuoteHidingAndRawURLRules() throws {
    let mediaURL = "https://t.co/media"
    let quoteURL = "https://t.co/quote"
    let webURL = "https://t.co/web"

    // Trailing .media with associatedAttachment and mixed Unicode whitespace hides completely.
    let trailingMediaText = "Body \(mediaURL) \t\r\n\u{00A0}\u{3000}"
    let trailingMedia = TextRenderer.render(
      TextDocument(
        rawText: trailingMediaText, textRevision: "r", indexUnit: .utf16,
        entities: [
          TextEntity(
            range: utf16Range(mediaURL, in: trailingMediaText), kind: .media, textRevision: "r",
            rawURL: mediaURL, expandedURL: "https://example.org/m", display: "pic.example/m",
            associatedAttachment: true)
        ]),
      recognizeEntities: false)
    #expect(trailingMedia.text == "Body  \t\r\n\u{00A0}\u{3000}")
    #expect(trailingMedia.runs.isEmpty)

    // Trailing .quote with associatedAttachment hides; without associatedAttachment stays visible.
    let trailingQuoteText = "Look \(quoteURL)\n  "
    let hiddenQuote = TextRenderer.render(
      TextDocument(
        rawText: trailingQuoteText, textRevision: "r", indexUnit: .utf16,
        entities: [
          TextEntity(
            range: utf16Range(quoteURL, in: trailingQuoteText), kind: .quote, textRevision: "r",
            rawURL: quoteURL, expandedURL: "https://example.org/q", associatedAttachment: true)
        ]),
      recognizeEntities: false)
    #expect(hiddenQuote.text == "Look \n  ")
    #expect(hiddenQuote.runs.isEmpty)

    let unattachedQuote = TextRenderer.render(
      TextDocument(
        rawText: trailingQuoteText, textRevision: "r", indexUnit: .utf16,
        entities: [
          TextEntity(
            range: utf16Range(quoteURL, in: trailingQuoteText), kind: .quote, textRevision: "r",
            rawURL: quoteURL, expandedURL: "https://example.org/q", display: "quote.example/q",
            associatedAttachment: false)
        ]),
      recognizeEntities: false)
    #expect(unattachedQuote.text == "Look quote.example/q\n  ")
    #expect(unattachedQuote.runs.count == 1)
    #expect(
      slice(unattachedQuote.runs[0].utf16Range, in: unattachedQuote.text) == "quote.example/q")

    // Trailing .url with associatedAttachment is never hidden; it uses display instead.
    let trailingURLText = "See \(webURL)  "
    let renderedURL = TextRenderer.render(
      TextDocument(
        rawText: trailingURLText, textRevision: "r", indexUnit: .utf16,
        entities: [
          TextEntity(
            range: utf16Range(webURL, in: trailingURLText), kind: .url, textRevision: "r",
            rawURL: webURL, expandedURL: "https://example.org/w", display: "example.org/w",
            associatedAttachment: true)
        ]),
      recognizeEntities: false)
    #expect(renderedURL.text == "See example.org/w  ")
    #expect(renderedURL.runs.count == 1)

    // Non-whitespace suffix prevents hiding and falls back to display replacement.
    let punctuatedMediaText = "See \(mediaURL) ."
    let punctuatedMedia = TextRenderer.render(
      TextDocument(
        rawText: punctuatedMediaText, textRevision: "r", indexUnit: .utf16,
        entities: [
          TextEntity(
            range: utf16Range(mediaURL, in: punctuatedMediaText), kind: .media, textRevision: "r",
            rawURL: mediaURL, expandedURL: "https://example.org/m", display: "pic.example/m",
            associatedAttachment: true)
        ]),
      recognizeEntities: false)
    #expect(punctuatedMedia.text == "See pic.example/m .")
    #expect(punctuatedMedia.runs.count == 1)

    // Mid-body .quote with associatedAttachment falls back to display, never hides.
    let midQuoteText = "\(quoteURL) tail"
    let midQuote = TextRenderer.render(
      TextDocument(
        rawText: midQuoteText, textRevision: "r", indexUnit: .utf16,
        entities: [
          TextEntity(
            range: utf16Range(quoteURL, in: midQuoteText), kind: .quote, textRevision: "r",
            rawURL: quoteURL, expandedURL: "https://example.org/q", display: "q.example",
            associatedAttachment: true)
        ]),
      recognizeEntities: false)
    #expect(midQuote.text == "q.example tail")
    #expect(midQuote.runs.count == 1)

    // Mismatched rawURL suppresses both hiding and display substitution.
    let mismatched = TextRenderer.render(
      TextDocument(
        rawText: mediaURL, textRevision: "r", indexUnit: .utf16,
        entities: [
          TextEntity(
            range: TextOffsets(0, mediaURL.utf16.count), kind: .media, textRevision: "r",
            rawURL: "https://t.co/other", expandedURL: "https://example.org/m",
            display: "pic.example/m", associatedAttachment: true)
        ]),
      recognizeEntities: false)
    #expect(mismatched.text == mediaURL)
    #expect(mismatched.runs.count == 1)
    #expect(mismatched.runs[0].target == .url(try #require(URL(string: "https://example.org/m"))))

    // Non-ASCII rawURL preserves Swift String canonical equivalence (NFD text vs NFC rawURL).
    let nfdURL = "https://example.org/cafe\u{0301}"
    let nfcURL = "https://example.org/caf\u{00E9}"
    let canonical = TextRenderer.render(
      TextDocument(
        rawText: nfdURL, textRevision: "r", indexUnit: .utf16,
        entities: [
          TextEntity(
            range: TextOffsets(0, nfdURL.utf16.count), kind: .url, textRevision: "r",
            rawURL: nfcURL, expandedURL: "https://example.org/cafe", display: "example.org/cafe")
        ]),
      recognizeEntities: false)
    #expect(canonical.text == "example.org/cafe")
    #expect(canonical.runs.count == 1)

    // The Kelvin sign has a canonical ASCII equivalent.
    let kelvin = "https://example.org/K"
    let asciiTarget = TextRenderer.render(
      TextDocument(
        rawText: kelvin, textRevision: "r", indexUnit: .utf16,
        entities: [
          TextEntity(
            range: TextOffsets(0, kelvin.utf16.count), kind: .url, textRevision: "r",
            rawURL: "https://example.org/K", display: "example.org")
        ]),
      recognizeEntities: false)
    #expect(asciiTarget.text == "example.org")
  }

  @Test func issuesOrderEntityIndexOverlapPriorityAndBudgets() throws {
    let rawText = "https://t.co/a @user #tag $AAPL"
    let entities = [
      TextEntity(range: TextOffsets(0, 14), kind: .mention, textRevision: "r", value: "inside"),
      TextEntity(
        range: TextOffsets(0, 14), kind: .url, textRevision: "r", rawURL: "https://t.co/a",
        expandedURL: "https://a.example", display: "a.example"),
      TextEntity(
        range: TextOffsets(0, 14), kind: .media, textRevision: "r", rawURL: "https://t.co/a",
        expandedURL: "https://media.example", display: "media.example", associatedAttachment: true),
      TextEntity(
        range: TextOffsets(15, 20), kind: .url, textRevision: "stale",
        rawURL: "https://x.example"),
      TextEntity(range: TextOffsets(20, 15), kind: .mention, textRevision: "r", value: "bad"),
      TextEntity(
        range: TextOffsets(15, 20), kind: .url, textRevision: "r", rawURL: "javascript:alert(1)",
        expandedURL: "https://user:pass@example.com"),
      TextEntity(range: TextOffsets(21, 25), kind: .hashtag, textRevision: "r", value: "tag"),
      TextEntity(range: TextOffsets(21, 25), kind: .cashtag, textRevision: "r", value: "AAPL"),
      TextEntity(range: TextOffsets(26, 31), kind: .cashtag, textRevision: "r", value: "AAPL"),
    ]
    let displayEdits = [
      TextEdit(range: TextOffsets(15, 20), replacement: "stale", textRevision: "old"),
      TextEdit(range: TextOffsets(5, 5), replacement: "empty", textRevision: "r"),
      TextEdit(range: TextOffsets(0, 14), replacement: "explicit", textRevision: "r"),
      TextEdit(range: TextOffsets(10, 16), replacement: "collides", textRevision: "r"),
    ]
    let rendered = TextRenderer.render(
      TextDocument(
        rawText: rawText, textRevision: "r", indexUnit: .utf16, entities: entities,
        displayEdits: displayEdits),
      recognizeEntities: false, maximumEntities: 8)

    #expect(rendered.text == "explicit @user #tag $AAPL")
    #expect(
      rendered.runs == [
        TextRun(
          utf16Range: TextOffsets(0, 8), kind: .media,
          target: .url(try #require(URL(string: "https://media.example")))),
        TextRun(utf16Range: TextOffsets(15, 19), kind: .hashtag, target: .hashtag("tag")),
      ])
    #expect(
      rendered.issues == [
        TextIssue(.budgetExceeded),
        TextIssue(.staleRevision, entityIndex: 3),
        TextIssue(.invalidRange, entityIndex: 4),
        TextIssue(.invalidURL, entityIndex: 5),
        TextIssue(.overlap, entityIndex: 1),
        TextIssue(.overlap, entityIndex: 0),
        TextIssue(.overlap, entityIndex: 7),
        TextIssue(.staleRevision),
        TextIssue(.invalidRange),
        TextIssue(.overlap),
        TextIssue(.overlap),
      ])

    let negativeBudget = TextRenderer.render(
      TextDocument(rawText: "plain", textRevision: "r", indexUnit: .utf16),
      recognizeEntities: false, maximumEntities: -1)
    #expect(negativeBudget.issues == [TextIssue(.budgetExceeded)])
  }

  @Test func utf16AndUnicodeScalarParityWithEmojiAndMidSurrogateRejection() {
    let rawText = "🕊️ &amp; 水 https://t.co/a 👨‍👩‍👧‍👦"
    let utf16Doc = TextDocument(
      rawText: rawText, textRevision: "r", indexUnit: .utf16,
      entities: [
        TextEntity(range: TextOffsets(0, 38), kind: .bold, textRevision: "r"),
        TextEntity(
          range: TextOffsets(12, 26), kind: .url, textRevision: "r", rawURL: "https://t.co/a",
          expandedURL: "https://example.org/a", display: "t.co/a"),
        TextEntity(range: TextOffsets(6, 11), kind: .italic, textRevision: "r"),
        TextEntity(range: TextOffsets(27, 38), kind: .code, textRevision: "r"),
      ],
      displayEdits: [
        TextEdit(range: TextOffsets(4, 9), replacement: "&", textRevision: "r")
      ])
    let scalarDoc = TextDocument(
      rawText: rawText, textRevision: "r", indexUnit: .unicodeScalar,
      entities: [
        TextEntity(range: TextOffsets(0, 33), kind: .bold, textRevision: "r"),
        TextEntity(
          range: TextOffsets(11, 25), kind: .url, textRevision: "r", rawURL: "https://t.co/a",
          expandedURL: "https://example.org/a", display: "t.co/a"),
        TextEntity(range: TextOffsets(5, 10), kind: .italic, textRevision: "r"),
        TextEntity(range: TextOffsets(26, 33), kind: .code, textRevision: "r"),
      ],
      displayEdits: [
        TextEdit(range: TextOffsets(3, 8), replacement: "&", textRevision: "r")
      ])

    let utf16Rendered = TextRenderer.render(utf16Doc, recognizeEntities: false)
    let scalarRendered = TextRenderer.render(scalarDoc, recognizeEntities: false)
    #expect(utf16Rendered == scalarRendered)
    #expect(utf16Rendered.text == "🕊️ & 水 t.co/a 👨‍👩‍👧‍👦")
    #expect(utf16Rendered.issues.isEmpty)
    #expect(
      utf16Rendered.runs.map { slice($0.utf16Range, in: utf16Rendered.text) } == [
        "🕊️ & 水 t.co/a 👨‍👩‍👧‍👦", "& 水", "t.co/a", "👨‍👩‍👧‍👦",
      ])

    // Mid-surrogate entity and edit ranges must be rejected with exact issue attribution.
    let invalidSurrogate = TextRenderer.render(
      TextDocument(
        rawText: rawText, textRevision: "r", indexUnit: .utf16,
        entities: [TextEntity(range: TextOffsets(1, 4), kind: .bold, textRevision: "r")],
        displayEdits: [TextEdit(range: TextOffsets(28, 30), replacement: "x", textRevision: "r")]),
      recognizeEntities: false)
    #expect(invalidSurrogate.text == rawText)
    #expect(invalidSurrogate.runs.isEmpty)
    #expect(
      invalidSurrogate.issues == [
        TextIssue(.invalidRange, entityIndex: 0),
        TextIssue(.invalidRange),
      ])
  }

  @Test func bulkMixedEditsOutOfOrderNestedEntitiesMatchLinearReference() {
    var rawText = ""
    var utf16Cursor = 0
    var entities: [TextEntity] = []
    var displayEdits: [TextEdit] = []
    var acceptedOracle: [(range: TextOffsets, replacement: String)] = []
    var expectedOutput = ""

    let segmentCount = 128
    for index in 0..<segmentCount {
      let prefix = "🕊️ &amp; 水 "
      let ampStart = utf16Cursor + 4
      let ampEnd = ampStart + 5
      displayEdits.append(
        TextEdit(range: TextOffsets(ampStart, ampEnd), replacement: "&", textRevision: "r"))
      acceptedOracle.append((TextOffsets(ampStart, ampEnd), "&"))

      let rawURL =
        index.isMultiple(of: 2)
        ? "https://example.org/long/path/\(index)" : "https://t.co/\(index)"
      let display =
        index.isMultiple(of: 2)
        ? "e/\(index)" : "expanded.example.org/item/\(index)"
      let urlStart = utf16Cursor + prefix.utf16.count
      let urlEnd = urlStart + rawURL.utf16.count
      acceptedOracle.append((TextOffsets(urlStart, urlEnd), display))

      let segmentEnd = urlEnd + 1
      rawText += prefix + rawURL + " "
      expectedOutput += "🕊️ & 水 " + display + " "

      // Add URL, inside-edit style, spanning-edit style, and nested suffix style.
      entities.append(
        TextEntity(
          range: TextOffsets(urlStart, urlEnd), kind: .url, textRevision: "r", rawURL: rawURL,
          expandedURL: "https://dest.example/\(index)", display: display))
      entities.append(
        TextEntity(
          range: TextOffsets(ampStart + 1, ampEnd - 1), kind: .code, textRevision: "r"))
      entities.append(
        TextEntity(
          range: TextOffsets(utf16Cursor, urlStart + 4), kind: .bold, textRevision: "r"))
      entities.append(
        TextEntity(
          range: TextOffsets(urlStart + 2, segmentEnd), kind: .italic, textRevision: "r"))
      utf16Cursor = segmentEnd
    }

    let trailingQuote = "https://t.co/quote-end"
    let quoteStart = utf16Cursor
    let quoteEnd = quoteStart + trailingQuote.utf16.count
    rawText += trailingQuote + " \t\n"
    expectedOutput += " \t\n"
    entities.append(
      TextEntity(
        range: TextOffsets(quoteStart, quoteEnd), kind: .quote, textRevision: "r",
        rawURL: trailingQuote, expandedURL: "https://dest.example/quote",
        associatedAttachment: true))
    acceptedOracle.append((TextOffsets(quoteStart, quoteEnd), ""))

    // Scramble entity and edit order to exercise sorting + out-of-order remapping.
    let scrambledEntities = Array(entities.reversed())
    let scrambledEdits = Array(displayEdits.reversed())
    let rendered = TextRenderer.render(
      TextDocument(
        rawText: rawText, textRevision: "r", indexUnit: .utf16, entities: scrambledEntities,
        displayEdits: scrambledEdits),
      recognizeEntities: false)

    #expect(rendered.text == expectedOutput)
    #expect(rendered.issues.isEmpty)

    let expectedRuns = scrambledEntities.enumerated().sorted {
      if $0.element.range.start != $1.element.range.start {
        return $0.element.range.start < $1.element.range.start
      }
      if $0.element.kind != $1.element.kind {
        let lhsPriority = $0.element.kind == .quote ? 0 : ($0.element.kind == .url ? 1 : 4)
        let rhsPriority = $1.element.kind == .quote ? 0 : ($1.element.kind == .url ? 1 : 4)
        if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }
      }
      return $0.offset < $1.offset
    }.compactMap { _, entity -> TextRun? in
      let remapped = TextOffsets(
        referenceRemap(entity.range.start, trailing: false, edits: acceptedOracle),
        referenceRemap(entity.range.end, trailing: true, edits: acceptedOracle))
      guard remapped.length > 0 else { return nil }
      let target: TextTarget? =
        entity.kind == .url
        ? entity.expandedURL.flatMap(URL.init(string:)).map(TextTarget.url) : nil
      return TextRun(utf16Range: remapped, kind: entity.kind, target: target)
    }

    #expect(rendered.runs == expectedRuns)
    #expect(rendered.runs.filter { $0.kind == .url }.count == segmentCount)
    #expect(rendered.runs.contains { $0.kind == .quote } == false)
  }

  @Test func plainTextAndRecognizerTriggersPreserveExactRecognition() {
    let plain = "普通短帖 12:30，没有链接或标签。🕊️"
    let plainUTF16 = TextRenderer.render(
      TextDocument(rawText: plain, textRevision: "r", indexUnit: .utf16))
    let plainScalar = TextRenderer.render(
      TextDocument(rawText: plain, textRevision: "r", indexUnit: .unicodeScalar))
    #expect(plainUTF16.text == plain)
    #expect(plainUTF16.runs.isEmpty)
    #expect(plainUTF16.issues.isEmpty)
    #expect(plainUTF16 == plainScalar)

    let mixed = "🕊️ HTTP://example.com/a. ＠alice ＃话题 ＄AAPL @bob #swift $NVDA"
    let recognizedUTF16 = TextRenderer.render(
      TextDocument(rawText: mixed, textRevision: "r", indexUnit: .utf16))
    let recognizedScalar = TextRenderer.render(
      TextDocument(rawText: mixed, textRevision: "r", indexUnit: .unicodeScalar))
    #expect(recognizedUTF16 == recognizedScalar)
    #expect(
      recognizedUTF16.runs.map(\.kind) == [
        .url, .mention, .hashtag, .cashtag, .mention, .hashtag, .cashtag,
      ])
    #expect(
      recognizedUTF16.runs.map { slice($0.utf16Range, in: recognizedUTF16.text) } == [
        "HTTP://example.com/a", "＠alice", "＃话题", "＄AAPL", "@bob", "#swift", "$NVDA",
      ])
  }
}
