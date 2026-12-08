import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct LegacyPostTextTests {
  private func fixture() throws -> [String: JSONValue] {
    let url = try #require(
      Bundle.module.url(
        forResource: "legacy-ampersands", withExtension: "json", subdirectory: "Fixtures"))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["provenance"]) == .string("synthetic"))
    return try #require(fixture.at(["payload"])?.objectValue)
  }

  private func document(_ post: [String: JSONValue], unit: TextIndexUnit = .unicodeScalar)
    async throws
    -> TextDocument
  {
    let query = QueryIdentity(account: AccountID(userID: "SYNTHETIC-OWNER"), timeline: .home)
    let value: JSONValue = .object([
      "timeline": .object([
        "instructions": .array([
          .object([
            "__typename": .string("TimelineAddEntries"),
            "entries": .array([
              .object([
                "entry_id": .string("SYNTHETIC-ENTRY"), "sort_index": .string("1"),
                "content": .object([
                  "__typename": .string("TimelineTimelineItem"),
                  "content": .object([
                    "__typename": .string("TimelineTweet"),
                    "tweet_results": .object(["result": .object(post)]),
                  ]),
                ]),
              ])
            ]),
          ])
        ])
      ])
    ])
    let batch = try await TimelineNormalizer.normalize(
      value,
      profile: NormalizationProfile(
        name: "synthetic-legacy-text", version: 1, timelinePath: ["timeline"], indexUnit: unit),
      context: NormalizationContext(
        query: query, direction: .refresh, responseRevision: "synthetic"))
    let content = try #require(batch.entities.posts.first?.content)
    switch content {
    case .value(.plain(let document)), .value(.note(let document)): return document
    default: throw NormalizationError.malformedInstructions
    }
  }

  @Test(arguments: [TextIndexUnit.unicodeScalar, .utf16])
  func legacyDisplayDecodeKeepsRawTextAndRemapsEmojiMentionsAndLinks(unit: TextIndexUnit)
    async throws
  {
    var post = try fixture()
    if unit == .utf16 {
      var legacy = try #require(post["legacy"]?.objectValue)
      var entities = try #require(legacy["entities"]?.objectValue)
      for key in ["user_mentions", "urls"] {
        let items = try #require(entities[key]?.arrayValue)
        entities[key] = .array(
          try items.map { item in
            var object = try #require(item.objectValue)
            let indices = try #require(object["indices"]?.arrayValue)
            object["indices"] = .array(
              try indices.map { .integer(try #require($0.integerValue) + 1) })
            return .object(object)
          })
      }
      legacy["entities"] = .object(entities)
      post["legacy"] = .object(legacy)
    }
    let text = try await document(post, unit: unit)
    #expect(text.rawText == "😀 A &amp; B @reader https://t.co/example")
    let rendered = TextRenderer.render(text, recognizeEntities: false)
    #expect(rendered.text == "😀 A & B @reader example.test/read")
    #expect(rendered.issues.isEmpty)
    #expect(rendered.runs.first { $0.kind == .mention }?.utf16Range == TextOffsets(9, 16))
    #expect(rendered.runs.first { $0.kind == .url }?.utf16Range == TextOffsets(17, 34))
    #expect(
      rendered.runs.first { $0.kind == .url }?.target
        == .url(URL(string: "https://example.test/read")!))
    let restored = try JSONDecoder().decode(TextDocument.self, from: JSONEncoder().encode(text))
    #expect(restored == text)
    #expect(TextRenderer.render(restored, recognizeEntities: false).text == rendered.text)
  }

  @Test func decodingIsOnceAndOnlyForTheObservedLegacyField() async throws {
    var post = try fixture()
    post["legacy"] = .object([
      "full_text": .string(
        "Literal &amp;amp; &amp;lt; &amp;gt; &lt;code&gt; &quot; &apos; &AMP; &LT; &GT; &#38; &#60; &#62; &#x3c; <code>"
      ),
      "entities": .object([:]),
    ])
    let legacy = try await document(post)
    #expect(
      TextRenderer.render(legacy).text
        == "Literal &amp; &lt; &gt; <code> &quot; &apos; &AMP; &LT; &GT; &#38; &#60; &#62; &#x3c; <code>"
    )
    post["details"] = .object(["full_text": .string("Modern literal &amp; &lt; &gt;")])
    let modern = try await document(post)
    #expect(
      modern.displayEdits.isEmpty
        && TextRenderer.render(modern).text == "Modern literal &amp; &lt; &gt;")
    post["note_tweet"] = .object([
      "note_tweet_results": .object([
        "result": .object([
          "text": .string("Note literal &amp; &lt; &gt;"), "entity_set": .object([:]),
        ])
      ])
    ])
    let note = try await document(post)
    #expect(
      note.displayEdits.isEmpty && TextRenderer.render(note).text == "Note literal &amp; &lt; &gt;")
    let typed = TextDocument(
      rawText: "Typed &amp; &lt; &gt;", textRevision: "editor", indexUnit: .utf16)
    #expect(TextRenderer.render(typed).text == "Typed &amp; &lt; &gt;")
  }

  @Test(arguments: [TextIndexUnit.unicodeScalar, .utf16])
  func legacyEntitiesRemapFollowingMentionsAndHashtags(unit: TextIndexUnit) async throws {
    var post = try fixture()
    let raw = "😀 Gameplay &gt; Graphics. &lt;&amp;&gt;@reader &amp;lt;&amp;gt;#topic"
    let shift = unit == .utf16 ? 1 : 0
    post["legacy"] = .object([
      "full_text": .string(raw),
      "entities": .object([
        "user_mentions": .array([
          .object([
            "indices": .array([.integer(Int64(39 + shift)), .integer(Int64(46 + shift))]),
            "screen_name": .string("reader"), "id_str": .string("SYNTHETIC-READER"),
          ])
        ]),
        "hashtags": .array([
          .object([
            "indices": .array([.integer(Int64(63 + shift)), .integer(Int64(69 + shift))]),
            "text": .string("topic"),
          ])
        ]),
      ]),
    ])
    let text = try await document(post, unit: unit)
    #expect(text.rawText == raw)
    #expect(
      text.entities.map(\.range)
        == [TextOffsets(39 + shift, 46 + shift), TextOffsets(63 + shift, 69 + shift)])
    #expect(text.displayEdits.map(\.replacement) == [">", "<", "&", ">", "&", "&"])
    #expect(
      text.displayEdits.map(\.range)
        == [
          TextOffsets(11 + shift, 15 + shift), TextOffsets(26 + shift, 30 + shift),
          TextOffsets(30 + shift, 35 + shift), TextOffsets(35 + shift, 39 + shift),
          TextOffsets(47 + shift, 52 + shift), TextOffsets(55 + shift, 60 + shift),
        ])
    let rendered = TextRenderer.render(text, recognizeEntities: false)
    #expect(rendered.text == "😀 Gameplay > Graphics. <&>@reader &lt;&gt;#topic")
    #expect(rendered.issues.isEmpty)
    #expect(rendered.runs.first { $0.kind == .mention }?.utf16Range == TextOffsets(27, 34))
    #expect(
      rendered.runs.first { $0.kind == .mention }?.target
        == .user(id: "SYNTHETIC-READER", name: "reader"))
    #expect(rendered.runs.first { $0.kind == .hashtag }?.utf16Range == TextOffsets(43, 49))
    #expect(rendered.runs.first { $0.kind == .hashtag }?.target == .hashtag("topic"))
  }

  @Test(arguments: [TextIndexUnit.unicodeScalar, .utf16])
  func linkDisplayReplacementOwnsItsRangeWithoutOverlappingLegacyEntityEdits(unit: TextIndexUnit)
    async throws
  {
    var post = try fixture()
    let link = "https://example.test/?a=&lt;&amp;b=&gt;"
    let prefix = "😀 &lt;"
    let start = unit == .utf16 ? prefix.utf16.count : prefix.unicodeScalars.count
    let end = start + link.utf16.count
    post["legacy"] = .object([
      "full_text": .string(prefix + link + "&gt;"),
      "entities": .object([
        "urls": .array([
          .object([
            "indices": .array([.integer(Int64(start)), .integer(Int64(end))]),
            "url": .string(link), "expanded_url": .string("https://example.test/?a=%3C&b=%3E"),
            "display_url": .string("example.test/link"),
          ])
        ])
      ]),
    ])
    let text = try await document(post, unit: unit)
    let rendered = TextRenderer.render(text, recognizeEntities: false)
    #expect(text.rawText == prefix + link + "&gt;")
    #expect(text.entities.first?.range == TextOffsets(start, end))
    #expect(
      text.displayEdits.map(\.range) == [TextOffsets(start - 4, start), TextOffsets(end, end + 4)])
    #expect(text.displayEdits.map(\.replacement) == ["<", ">"])
    #expect(rendered.text == "😀 <example.test/link>" && rendered.issues.isEmpty)
    #expect(rendered.runs.first?.utf16Range == TextOffsets(4, 21))
    #expect(
      rendered.runs.first?.target
        == .url(URL(string: "https://example.test/?a=%3C&b=%3E")!))
  }
}
