import Foundation
import RoostText
import Testing

struct ComposerTextTests {
  @Test func detectsEmptyAndPartialMentionsUsingUTF16Coordinates() throws {
    let text = "😀 Hi @rea"
    let caret = TextOffsets(text.utf16.count, text.utf16.count)
    let query = try #require(ComposerText.mentionQuery(in: text, selection: caret))
    #expect(query.prefix == "rea")
    #expect(query.range == TextOffsets(6, 10))
    let empty = try #require(
      ComposerText.mentionQuery(in: "Hi @", selection: TextOffsets(4, 4)))
    #expect(empty.prefix.isEmpty)
    #expect(empty.range == TextOffsets(3, 4))
  }

  @Test(arguments: ["reader@example", "https://example.test/@reader", "@abcdefghijklmnop", "@a\n"])
  func ignoresEmailsURLsOverlongHandlesAndPreviousLines(_ text: String) {
    #expect(
      ComposerText.mentionQuery(
        in: text, selection: TextOffsets(text.utf16.count, text.utf16.count)) == nil)
  }

  @Test func selectedTextInvalidBoundariesAndIMECompositionNeverOfferCompletion() {
    #expect(ComposerText.mentionQuery(in: "@reader", selection: TextOffsets(0, 7)) == nil)
    #expect(ComposerText.mentionQuery(in: "😀 @r", selection: TextOffsets(1, 1)) == nil)
    #expect(ComposerText.mentionQuery(in: "@r", selection: TextOffsets(Int.max, Int.max)) == nil)
    #expect(
      ComposerText.mentionQuery(in: "@r", selection: TextOffsets(2, 2), isComposing: true) == nil)
  }

  @Test func completingInTheMiddleReplacesTheWholeHandleWithoutEatingPunctuation() throws {
    let text = "😀 @reader, thanks"
    let caret = TextOffsets(7, 7)
    let query = try #require(ComposerText.mentionQuery(in: text, selection: caret))
    #expect(query.prefix == "rea")
    let edit = try #require(
      ComposerText.completing(query, username: "writer", in: text, selection: caret))
    #expect(edit.text == "😀 @writer, thanks")
    #expect(edit.selection == TextOffsets(10, 10))
  }

  @Test func completionAddsOneTrailingSpaceOnlyAtTheEndAndNormalizesFullWidthAt() throws {
    for text in ["@rea", "＠rea"] {
      let caret = TextOffsets(text.utf16.count, text.utf16.count)
      let query = try #require(ComposerText.mentionQuery(in: text, selection: caret))
      let edit = try #require(
        ComposerText.completing(query, username: "reader", in: text, selection: caret))
      #expect(edit.text == "@reader ")
      #expect(edit.selection == TextOffsets(8, 8))
    }
    let query = try #require(
      ComposerText.mentionQuery(in: "@rea next", selection: TextOffsets(4, 4)))
    #expect(
      ComposerText.completing(
        query, username: "reader", in: "@rea next", selection: TextOffsets(4, 4))?.text
        == "@reader next")
  }

  @Test func staleSuggestionsAndInvalidHandlesCannotReplaceCurrentText() throws {
    let query = try #require(ComposerText.mentionQuery(in: "@rea", selection: TextOffsets(4, 4)))
    #expect(
      ComposerText.completing(query, username: "reader", in: "@other", selection: TextOffsets(6, 6))
        == nil)
    #expect(
      ComposerText.completing(query, username: "reader", in: "@rea", selection: TextOffsets(3, 3))
        == nil)
    for name in ["", "a b", "reader\n", "😀", "abcdefghijklmnop"] {
      #expect(
        ComposerText.completing(query, username: name, in: "@rea", selection: TextOffsets(4, 4))
          == nil)
    }
  }

  @Test func editorEntityRecognitionKeepsTheOriginalPlainText() {
    let text = "@reader #中文 $AAPL https://example.test"
    let document = TextDocument(rawText: text, textRevision: "editor", indexUnit: .utf16)
    let rendered = TextRenderer.render(document)
    #expect(rendered.text == text)
    #expect(rendered.runs.map(\.kind) == [.mention, .hashtag, .cashtag, .url])
  }

  /// The topic token is scanned by Character: a letter outside the BMP after the caret is part
  /// of the same topic and is replaced with it.
  @Test func hashtagQueryKeepsAstralLettersInTheToken() throws {
    let text = "#a𐐀 结束"
    // The caret sits after "a", i.e. one UTF-16 unit into the topic.
    let query = try #require(
      ComposerText.hashtagQuery(in: text, selection: TextOffsets(2, 2)))
    #expect(query.prefix == "#a𐐀", "the whole topic, including the astral letter")
    #expect(query.range.start == 0)
    #expect(query.range.end == 4)
    let edit = try #require(
      ComposerText.completing(query, topic: "#alpha", in: text, selection: TextOffsets(2, 2)))
    #expect(edit.text == "#alpha 结束")
    #expect(!edit.text.contains("𐐀"))
  }

  @Test func hashtagQueryStopsAtPunctuationAndKeepsOtherTopics() throws {
    let text = "#first and #sec, end"
    let query = try #require(
      ComposerText.hashtagQuery(in: text, selection: TextOffsets(14, 14)))
    #expect(query.prefix == "#sec")
    let edit = try #require(
      ComposerText.completing(query, topic: "#second", in: text, selection: TextOffsets(14, 14)))
    #expect(edit.text == "#first and #second, end")
  }
}
