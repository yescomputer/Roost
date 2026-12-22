import Foundation
import RoostLinks
import RoostText
import Testing

struct TextTests {
  private func range(_ needle: String, in text: String, last: Bool = false) -> TextOffsets {
    let range = (text as NSString).range(of: needle, options: last ? .backwards : [])
    return TextOffsets(range.location, range.location + range.length)
  }

  @Test func test_TEXT_01_scalarOffsetsConvertExactlyOnce() {
    #expect(
      TextCoordinates.utf16(TextOffsets(2, 3), in: "A😀B", unit: .unicodeScalar) == TextOffsets(3, 4)
    )
    #expect(TextCoordinates.utf16(TextOffsets(3, 4), in: "A😀B", unit: .utf16) == TextOffsets(3, 4))
    #expect(TextCoordinates.utf16(TextOffsets(2, 3), in: "A😀B", unit: .utf16) == nil)
    #expect(TextCoordinates.utf16(TextOffsets(-1, 3), in: "A😀B", unit: .unicodeScalar) == nil)
  }

  @Test func test_TEXT_02_allRangesRemapAcrossMultipleURLReplacements() throws {
    let text = "A https://t.co/a B https://t.co/b C"
    let entities = [
      TextEntity(
        range: range("https://t.co/a", in: text), kind: .url, textRevision: "r",
        rawURL: "https://t.co/a", expandedURL: "https://a.example/full", display: "a.test"),
      TextEntity(
        range: range("https://t.co/b", in: text), kind: .url, textRevision: "r",
        rawURL: "https://t.co/b", expandedURL: "https://b.example/full",
        display: "long.example/path"),
      TextEntity(range: TextOffsets(0, text.utf16.count), kind: .bold, textRevision: "r"),
      TextEntity(range: range("https://t.co/b C", in: text), kind: .italic, textRevision: "r"),
    ]
    let rendered = TextRenderer.render(
      TextDocument(rawText: text, textRevision: "r", indexUnit: .utf16, entities: entities),
      recognizeEntities: false)
    #expect(rendered.text == "A a.test B long.example/path C")
    let links = rendered.runs.filter { $0.kind == .url }
    #expect(
      links.map {
        (rendered.text as NSString).substring(
          with: NSRange(location: $0.utf16Range.start, length: $0.utf16Range.length))
      } == ["a.test", "long.example/path"])
    #expect(
      rendered.runs.first { $0.kind == .bold }?.utf16Range
        == TextOffsets(0, rendered.text.utf16.count))
    let attributed = rendered.attributedString()
    #expect(
      attributed.runs.contains {
        $0.inlinePresentationIntent?.contains([.stronglyEmphasized, .emphasized]) == true
      })
    #expect(attributed.runs.compactMap(\.link).contains(URL(string: "https://b.example/full")))
  }

  @Test func test_TEXT_03_displayLabelNeverDeterminesNavigation() {
    let text = "https://t.co/abc"
    let entity = TextEntity(
      range: TextOffsets(0, text.utf16.count), kind: .url, textRevision: "r", rawURL: text,
      expandedURL: "https://example.com/complete?value=1", display: "example.com/…")
    let rendered = TextRenderer.render(
      TextDocument(rawText: text, textRevision: "r", indexUnit: .utf16, entities: [entity]),
      recognizeEntities: false)
    #expect(
      rendered.runs.first?.target?.url?.absoluteString == "https://example.com/complete?value=1")
    let fallback = TextEntity(
      range: entity.range, kind: .url, textRevision: "r", rawURL: text,
      expandedURL: "javascript:alert(1)", display: "truncated")
    #expect(
      TextRenderer.render(
        TextDocument(rawText: text, textRevision: "r", indexUnit: .utf16, entities: [fallback]),
        recognizeEntities: false
      ).runs.first?.target?.url?.absoluteString == text)
  }

  @Test func test_TEXT_04_badEntitiesKeepBodyAndValidDecoration() {
    let text = "hello @user"
    let entities = [
      TextEntity(range: range("@user", in: text), kind: .mention, textRevision: "r", value: "user"),
      TextEntity(
        range: TextOffsets(-1, Int.max), kind: .url, textRevision: "r",
        rawURL: "https://example.com"),
    ]
    let result = TextRenderer.render(
      TextDocument(rawText: text, textRevision: "r", indexUnit: .utf16, entities: entities),
      recognizeEntities: false)
    #expect(result.text == text)
    #expect(result.runs.count == 1)
    #expect(result.issues.first?.reason == .invalidRange)
  }

  @Test func test_TEXT_05_URLsTakePriorityOverNestedHashtagsAndMentions() {
    let result = TextRenderer.render(
      TextDocument(
        rawText: "https://a.example/p#tag #tag @user", textRevision: "r", indexUnit: .utf16))
    #expect(result.runs.map(\.kind) == [.url, .hashtag, .mention])
    #expect(result.runs.filter { $0.kind == .hashtag }.first?.target == .hashtag("tag"))
  }

  @Test func test_TEXT_06_fullWidthTagsAndIDNAreHandledWithoutInventingLinks() {
    let result = TextRenderer.render(
      TextDocument(
        rawText: "＠alice ＃话题 https://例え.テスト/path", textRevision: "r", indexUnit: .unicodeScalar))
    #expect(result.runs.map(\.kind) == [.mention, .hashtag, .url])
    #expect(result.runs.last?.target?.url?.host != nil)
    #expect(SafeTextURL.parse("https://exa mple.com") == nil)
    #expect(SafeTextURL.parse("https://\u{200D}.com") == nil)
    #expect(SafeTextURL.parse("https://user:password@example.com") == nil)
  }

  @Test func test_TEXT_07_onlyTheAssociatedTrailingOccurrenceIsHidden() {
    let url = "https://t.co/a"
    let text = "\(url) middle \(url)  "
    let entities = [
      TextEntity(
        range: range(url, in: text), kind: .media, textRevision: "r", rawURL: url,
        associatedAttachment: true),
      TextEntity(
        range: range(url, in: text, last: true), kind: .media, textRevision: "r", rawURL: url,
        associatedAttachment: true),
    ]
    let document = TextDocument(
      rawText: text, textRevision: "r", indexUnit: .utf16, entities: entities)
    let result = TextRenderer.render(document, recognizeEntities: false)
    #expect(result.text == "\(url) middle   ")
    #expect(result.runs.count == 1)
    #expect(document.entities.count == 2)
  }

  @Test func test_TEXT_08_staleRangesAreRejectedAndExplicitEditsRemap() {
    let entity = TextEntity(
      range: TextOffsets(2, 7), kind: .mention, textRevision: "r", value: "user")
    let document = TextDocument(
      rawText: "A @user", textRevision: "r", indexUnit: .utf16, entities: [entity],
      displayEdits: [
        TextEdit(range: TextOffsets(0, 2), replacement: "Long prefix ", textRevision: "r")
      ])
    #expect(
      TextRenderer.render(document, recognizeEntities: false).runs.first?.utf16Range
        == TextOffsets(12, 17))
    let stale = TextDocument(
      rawText: "Long prefix @user", textRevision: "changed", indexUnit: .utf16, entities: [entity])
    let result = TextRenderer.render(stale, recognizeEntities: false)
    #expect(result.runs.isEmpty)
    #expect(result.issues.first?.reason == .staleRevision)
  }

  @Test func test_TEXT_09_emojiSegmentationIsSeparateFromProtocolOffsets() {
    let mixed = "👨‍👩‍👧‍👦A"
    #expect(
      TextCoordinates.utf16(TextOffsets(7, 8), in: mixed, unit: .unicodeScalar)
        == TextOffsets(11, 12))
  }

  @Test func test_MODEL_08_sourceHTMLHasNoActiveContentAndDecodesOnce() {
    #expect(
      SourceHTML.displayText(#"<a href="javascript:alert(1)">Example &amp; Co</a>"#)
        == "Example & Co")
    #expect(SourceHTML.displayText(" plain text ") == "plain text")
    #expect(SourceHTML.displayText("   ") == "")
    #expect(SourceHTML.displayText("one <broken") == "one <broken")
    #expect(SourceHTML.displayText("<script>secret<script>bad</script>visible") == "visible")
    #expect(SourceHTML.displayText("&amp;lt;") == "&lt;")
    #expect(SourceHTML.displayText("2 < 3") == "2 < 3")
  }

  @Test func linksMarkedAsAttachmentsHideOnlyWhereTheyEndTheText() {
    let article = "https://t.co/article"
    let other = "https://t.co/other"
    let text = "Read \(article) or \(other) then \(article) "
    let entities = [
      TextEntity(
        range: range(article, in: text), kind: .url, textRevision: "r", rawURL: article,
        expandedURL: "https://x.com/i/article/1", display: "x.com/i/article/1"),
      TextEntity(
        range: range(other, in: text), kind: .url, textRevision: "r", rawURL: other,
        expandedURL: "https://example.com", display: "example.com"),
      TextEntity(
        range: range(article, in: text, last: true), kind: .url, textRevision: "r",
        rawURL: article, expandedURL: "https://x.com/i/article/1", display: "x.com/i/article/1"),
    ]
    let document = TextDocument(
      rawText: text, textRevision: "r", indexUnit: .utf16, entities: entities)
    #expect(
      TextRenderer.render(document, recognizeEntities: false).text
        == "Read x.com/i/article/1 or example.com then x.com/i/article/1 ")
    let marked = document.associatingLinks { $0.expandedURL == "https://x.com/i/article/1" }
    #expect(marked.entities.map(\.associatedAttachment) == [true, false, true])
    #expect(
      TextRenderer.render(marked, recognizeEntities: false).text
        == "Read x.com/i/article/1 or example.com then  ")
    #expect(document.associatingLinks { _ in false } == document)
  }

  @Test func recognizedAddressesTakeTheCallersDisplayText() {
    let document = TextDocument(
      rawText: "Site https://www.example.com/roost/ and @alice", textRevision: "r",
      indexUnit: .utf16)
    let result = TextRenderer.render(
      document, recognizedURLDisplay: { $0.host(percentEncoded: false) ?? "" })
    #expect(result.text == "Site www.example.com and @alice")
    #expect(result.runs.map(\.kind) == [.url, .mention])
    #expect(result.runs.first?.target?.url?.absoluteString == "https://www.example.com/roost/")
    #expect(
      TextRenderer.render(document).text == "Site https://www.example.com/roost/ and @alice")
  }

  @Test func plainTextDecodesItsCharacterReferencesOnce() {
    #expect(SourceHTML.decodeEntitiesOnce("R&amp;D &lt;3 &#39;ok&#39;") == "R&D <3 'ok'")
    #expect(SourceHTML.decodeEntitiesOnce("&amp;lt; & a &b;") == "&lt; & a &b;")
  }
}
