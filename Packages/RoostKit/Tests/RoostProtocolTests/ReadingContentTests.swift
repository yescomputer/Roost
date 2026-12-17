import Foundation
import RoostDomain
import RoostIdentity
import RoostText
import Testing

@testable import RoostProtocol

struct ReadingContentTests {
  private func state(focal: String = "post", direction: LoadDirection = .refresh) throws
    -> NormalizationState
  {
    NormalizationState(
      profile: try NormalizationProfile(
        name: "reading", version: 1, timelinePath: [], indexUnit: .unicodeScalar),
      context: NormalizationContext(
        query: QueryIdentity(
          account: AccountID(userID: "viewer"),
          timeline: .post, owner: focal), direction: direction, responseRevision: "fresh",
        fetchedAt: Date(timeIntervalSince1970: 100)))
  }
  private func json(_ value: [String: Any]) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: JSONSerialization.data(withJSONObject: value))
  }
  private func note(text: String = "Context source", id: String = "note") -> [String: Any] {
    [
      "has_birdwatch_notes": true,
      "birdwatch_pivot": [
        "note": ["rest_id": id], "title": "Context provided by readers",
        "destinationUrl": "https://twitter.com/i/birdwatch/n/" + id,
        "subtitle": [
          "text": text,
          "entities": [
            [
              "fromIndex": 8, "toIndex": 14,
              "ref": [
                "type": "TimelineUrl", "urlType": "ExternalUrl",
                "url": "https://example.invalid/source",
              ],
            ]
          ],
        ],
        "footer": [
          "text": "Shown when others rate helpful.",
          "entities": [["ref": ["url": "https://x.com/i/flow/join-birdwatch"]]],
        ],
        "footerIconType": "BirdwatchEyeOff", "callToAction": ["prompt": "Rate this note"],
      ],
    ]
  }
  private func article(text: String = "Read source", offset: Int = 5, length: Int = 6)
    -> [String: Any]
  {
    [
      "article": [
        "article_results": [
          "result": [
            "rest_id": "article", "title": "Title",
            "preview_text": "Summary",
            "content_state": [
              "blocks": [
                [
                  "key": "block", "type": "unstyled", "text": text,
                  "entityRanges": [["key": 0, "offset": offset, "length": length]],
                  "inlineStyleRanges": [],
                ],
                [
                  "type": "atomic", "text": " ",
                  "entityRanges": [["key": 1, "offset": 0, "length": 1]],
                ],
              ],
              "entityMap": [
                [
                  "key": "0",
                  "value": ["type": "LINK", "data": ["url": "https://example.invalid/source"]],
                ],
                [
                  "key": "1",
                  "value": ["type": "MEDIA", "data": ["mediaItems": [["mediaId": "image"]]]],
                ],
              ],
            ],
            "media_entities": [
              [
                "media_id": "image",
                "media_info": [
                  "__typename": "ApiImage",
                  "original_img_url": "https://example.invalid/image.png",
                  "original_img_width": 120, "original_img_height": 80,
                ],
              ]
            ],
          ]
        ]
      ]
    ]
  }

  @Test func observedCapturesKeepStructureAndAreNeverSyntheticText() throws {
    for name in ["article-native", "community-note-native"] {
      let url = try #require(
        Bundle.module.url(
          forResource: name, withExtension: "json", subdirectory: "Fixtures/Reading"))
      let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
      #expect(fixture.at(["provenance"])?.stringValue == "redacted-capture")
      if name == "article-native" {
        let raw = try #require(fixture.at(["payload", "article", "article_results", "result"]))
        #expect(raw.at(["content_state", "blocks"])?.arrayValue?.count == 86)
        #expect(raw.at(["content_state", "entityMap"])?.arrayValue?.count == 50)
        #expect(raw.at(["media_entities"])?.arrayValue?.count == 21)
      } else {
        #expect(fixture.at(["payload", "has_birdwatch_notes"])?.boolValue == true)
        #expect(
          fixture.at(["payload", "birdwatch_pivot", "subtitle", "entities"])?.arrayValue?.count == 3
        )
      }
    }
  }
  @Test func articleFullBodyKeepsIdentityCaptionLinkAndMediaOrder() throws {
    var state = try state()
    guard
      case .value(let result) = state.article(
        try json(article()), post: PostIdentity(postID: "post"))
    else {
      Issue.record("No article")
      return
    }
    #expect(result.id == "article" && result.readingStatus == .full)
    let body = try #require(result.body)
    #expect(body.blocks.count == 2 && body.blocks[0].text.rawText == "Read source")
    #expect(
      TextRenderer.render(body.blocks[0].text).runs.first?.target?.url?.host == "example.invalid")
    #expect(body.blocks[1].media.first?.id == .remote("image"))
    #expect(body.media.count == 1 && result.fetchedAt == Date(timeIntervalSince1970: 100))
    #expect(
      try JSONDecoder().decode(ArticlePreview.self, from: JSONEncoder().encode(result)) == result)
  }
  /// Draft.js offsets count UTF-16 units: a paragraph with an emoji keeps its link, and only a
  /// range that would split the emoji falls back to a source.
  @Test func nonBMPTextKeepsUTF16OffsetsAndDropsOnlyARangeInsideAnEmoji() throws {
    var state = try state()
    guard
      case .value(let result) = state.article(
        try json(article(text: "🐦 Read source", offset: 8)), post: PostIdentity(postID: "post"))
    else {
      Issue.record("Missing expected normalized content")
      return
    }
    let block = try #require(result.body?.blocks.first)
    #expect(block.text.rawText == "🐦 Read source" && block.sources.isEmpty)
    #expect(block.text.entities.map(\.range) == [TextOffsets(8, 14)])
    guard
      case .value(let split) = state.article(
        try json(article(text: "🐦 Read source", offset: 1, length: 3)),
        post: PostIdentity(postID: "post"))
    else {
      Issue.record("Missing expected normalized content")
      return
    }
    let fallback = try #require(split.body?.blocks.first)
    #expect(fallback.text.entities.isEmpty && fallback.sources.count == 1)
    guard
      case .value(.provided(let note)) = state.communityNote(
        try json(note(text: "🐦 Context source")), post: PostIdentity(postID: "post"))
    else {
      Issue.record("Missing expected normalized content")
      return
    }
    #expect(note.sources.first?.label == "example.invalid" && note.text.hasPrefix("🐦"))
  }
  @Test func noteIsIndependentOfCaptionAndQuotedPostOwnership() throws {
    var state = try state(focal: "outer")
    var original = note()
    original["rest_id"] = "original"
    original["legacy"] = ["full_text": "Caption"]
    let outer = try json([
      "rest_id": "outer", "has_birdwatch_notes": false,
      "legacy": ["full_text": "Quote caption"], "quoted_status_result": ["result": original],
    ])
    _ = try state.post(outer)
    let quoted = try #require(state.entities.posts.first { $0.id.postID == "original" })
    guard case .value(.provided(let note)) = quoted.communityNote else {
      Issue.record("Missing exact quoted context")
      return
    }
    #expect(note.id == "note" && note.sources.count == 1)
    #expect(
      note.sources[0].label == "source" && note.explanation == "Shown when others rate helpful.")
    #expect(note.url.path.hasSuffix("/note"))
    #expect(state.entities.posts.first { $0.id.postID == "outer" }?.communityNote == .null)
    guard case .value(.plain(let caption)) = quoted.content else {
      Issue.record("Missing expected normalized content")
      return
    }
    #expect(caption.rawText == "Caption")
  }
  @Test func omissionNullAndPresenceHaveDistinctRefreshSemantics() throws {
    let post = PostIdentity(postID: "post")
    var fresh = try state()
    var partial = try state(direction: .append)
    #expect(fresh.article(.object([:]), post: post) == .null)
    #expect(fresh.communityNote(.object([:]), post: post) == .null)
    #expect(partial.article(.object([:]), post: post) == .missing)
    #expect(partial.communityNote(.object([:]), post: post) == .missing)
    #expect(
      partial.communityNote(try json(["has_birdwatch_notes": true]), post: post)
        == .value(.unavailable))
    #expect(partial.communityNote(try json(["has_birdwatch_notes": false]), post: post) == .null)
    #expect(
      partial.article(try json(["article": ["article_results": ["result": [:]]]]), post: post)
        == .null)
  }
  @Test func invalidNoteIdentityURLAndOversizedTextCannotBecomeProvided() throws {
    var state = try state()
    let post = PostIdentity(postID: "post")
    for destination in [
      "https://twitter.com/i/birdwatch/n/other", "javascript:alert(1)",
      "https://example.invalid/i/birdwatch/n/note",
    ] {
      var raw = note()
      var pivot = try #require(raw["birdwatch_pivot"] as? [String: Any])
      pivot["destinationUrl"] = destination
      raw["birdwatch_pivot"] = pivot
      #expect(state.communityNote(try json(raw), post: post) == .value(.unavailable))
    }
    #expect(
      state.communityNote(try json(note(text: String(repeating: "a", count: 65_537))), post: post)
        == .value(.unavailable))
  }
  @Test func olderArticleSummaryDecodesAndFreshSummaryCannotClaimFullBody() throws {
    let old = try json(["id": "article", "title": "Title", "preview": "Summary"])
    let preview = try JSONDecoder().decode(ArticlePreview.self, from: JSONEncoder().encode(old))
    #expect(preview.body == nil && preview.readingStatus == nil)
    var state = try state()
    guard
      case .value(let result) = state.article(
        try json([
          "article": [
            "article_results": ["result": ["rest_id": "article", "preview_text": "Summary"]]
          ]
        ]), post: PostIdentity(postID: "post"))
    else {
      Issue.record("Missing expected normalized content")
      return
    }
    #expect(result.body == nil && result.readingStatus == .summary)
  }
  @Test func unavailableQuotedArticleRetainsExactPostIdentityAndNeverUsesArticleID() throws {
    var state = try state()
    _ = try state.post(
      try json([
        "rest_id": "post", "legacy": ["quoted_status_id_str": "missing-post"],
        "quoted_status_result": ["result": [:]],
      ]))
    #expect(
      state.entities.posts.first?.quote
        == .value(.unavailable(PostIdentity(postID: "missing-post"), reason: nil)))
  }
  @Test func unknownAtomicMediaAndMalformedBodyRemainExplicit() throws {
    var state = try state()
    for body in [
      ["blocks": [["type": "atomic", "text": " "]], "entityMap": []],
      ["blocks": [["type": "new-format", "text": "Keep this text"]], "entityMap": []],
    ] as [[String: Any]] {
      guard
        case .value(let result) = state.article(
          try json([
            "article": [
              "article_results": [
                "result": [
                  "rest_id": "article", "content_state": body,
                ]
              ]
            ]
          ]), post: PostIdentity(postID: "post"))
      else {
        Issue.record("Missing expected normalized content")
        return
      }
      #expect(result.readingStatus == .incomplete && result.body?.blocks.count == 1)
    }
    guard
      case .value(let result) = state.article(
        try json([
          "article": [
            "article_results": [
              "result": [
                "rest_id": "article", "content_state": ["blocks": "malformed"],
              ]
            ]
          ]
        ]), post: PostIdentity(postID: "post"))
    else {
      Issue.record("Missing expected normalized content")
      return
    }
    #expect(result.readingStatus == .unavailable && result.body == nil)
  }
  @Test func malformedNoteSourceCannotRemoveContextOrAddUnsafeLinks() throws {
    var state = try state()
    var raw = note()
    var pivot = try #require(raw["birdwatch_pivot"] as? [String: Any])
    pivot["subtitle"] = [
      "text": "Keep this context",
      "entities": [
        [
          "fromIndex": -1, "toIndex": 999,
          "ref": ["type": "TimelineUrl", "urlType": "ExternalUrl", "url": "javascript:alert(1)"],
        ]
      ],
    ]
    raw["birdwatch_pivot"] = pivot
    guard
      case .value(.provided(let context)) = state.communityNote(
        try json(raw), post: PostIdentity(postID: "post"))
    else {
      Issue.record("Missing expected normalized content")
      return
    }
    #expect(context.text == "Keep this context" && context.sources.isEmpty)
  }

  @Test func sourceAndDecorationBudgetsCannotClaimCompleteContentAfterTruncation() throws {
    var state = try state()
    var raw = note()
    var pivot = try #require(raw["birdwatch_pivot"] as? [String: Any])
    pivot["subtitle"] = [
      "text": "Context", "entities": Array(repeating: ["fromIndex": 0], count: 129),
    ]
    raw["birdwatch_pivot"] = pivot
    #expect(
      state.communityNote(try json(raw), post: PostIdentity(postID: "post")) == .value(.unavailable)
    )
    let body: [String: Any] = [
      "blocks": [
        [
          "type": "unstyled", "text": "Text",
          "inlineStyleRanges": Array(
            repeating: ["style": "BOLD", "offset": 0, "length": 4], count: 4097),
        ]
      ], "entityMap": [],
    ]
    guard
      case .value(let result) = state.article(
        try json([
          "article": [
            "article_results": [
              "result": [
                "rest_id": "article", "content_state": body,
              ]
            ]
          ]
        ]), post: PostIdentity(postID: "post"))
    else {
      Issue.record("Missing expected normalized content")
      return
    }
    #expect(
      result.readingStatus == .incomplete && result.body?.blocks.first?.text.rawText == "Text")
  }

  @Test func articleEmbeddedTweetEntityPreservesPostIdentityAndRejectsMalformedID() throws {
    var state = try state()
    let validBody: [String: Any] = [
      "blocks": [
        [
          "type": "unstyled", "text": "Intro paragraph", "entityRanges": [],
          "inlineStyleRanges": [],
        ],
        [
          "type": "atomic", "text": " ",
          "entityRanges": [["key": 0, "offset": 0, "length": 1]],
          "inlineStyleRanges": [],
        ],
      ],
      "entityMap": [
        [
          "key": "0",
          "value": ["type": "TWEET", "data": ["tweetId": "190000123456"]],
        ]
      ],
    ]
    guard
      case .value(let valid) = state.article(
        try json([
          "article": [
            "article_results": ["result": ["rest_id": "article-tweet", "content_state": validBody]]
          ]
        ]), post: PostIdentity(postID: "post"))
    else {
      Issue.record("Missing expected normalized article")
      return
    }
    #expect(valid.readingStatus == .full)
    #expect(valid.body?.blocks.count == 2)
    #expect(valid.body?.blocks[1].embeddedPost == PostIdentity(postID: "190000123456"))

    let malformedBody: [String: Any] = [
      "blocks": [
        [
          "type": "atomic", "text": " ",
          "entityRanges": [["key": 0, "offset": 0, "length": 1]],
          "inlineStyleRanges": [],
        ]
      ],
      "entityMap": [
        [
          "key": "0",
          "value": ["type": "TWEET", "data": ["tweetId": "../bad/id"]],
        ]
      ],
    ]
    guard
      case .value(let malformed) = state.article(
        try json([
          "article": [
            "article_results": [
              "result": ["rest_id": "article-bad-tweet", "content_state": malformedBody]
            ]
          ]
        ]), post: PostIdentity(postID: "post"))
    else {
      Issue.record("Missing expected normalized article")
      return
    }
    #expect(malformed.readingStatus == .incomplete)
    #expect(malformed.body?.blocks.first?.embeddedPost == nil)
  }

  @Test func linkCardsNameTheirSiteFromTheVanityURLAndNeverTakeItAsATarget() throws {
    let url = try #require(
      Bundle.module.url(
        forResource: "summary_large_image", withExtension: "json", subdirectory: "Fixtures/Cards"))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    var normalizer = try state()
    guard case .value(let card) = normalizer.card(fixture.at(["payload"])) else {
      Issue.record("The fixture's card did not decode")
      return
    }
    #expect(card.domain == "example.invalid")
    #expect(card.url.absoluteString == "https://example.invalid/cards/walk")

    func decode(vanity: String?, domain: String?) throws -> (PostCard?, [DecodeIssue]) {
      var bindings: [[String: Any]] = [
        ["key": "title", "value": ["type": "STRING", "string_value": "Title"]]
      ]
      if let vanity {
        bindings.append(["key": "vanity_url", "value": ["type": "STRING", "string_value": vanity]])
      }
      if let domain {
        bindings.append(["key": "domain", "value": ["type": "STRING", "string_value": domain]])
      }
      let raw = try json([
        "legacy": [
          "name": "summary_large_image", "url": "https://t.co/SYNTHETIC",
          "binding_values": bindings,
        ]
      ])
      var normalizer = try state()
      guard case .value(let decoded) = normalizer.card(raw) else { return (nil, normalizer.issues) }
      return (decoded, normalizer.issues)
    }
    let vanity = try decode(vanity: "www.Example.invalid", domain: "other.invalid")
    #expect(vanity.0?.domain == "example.invalid" && vanity.1.isEmpty)
    let fallback = try decode(vanity: "https://example.invalid/path", domain: "other.invalid")
    #expect(fallback.0?.domain == "other.invalid")
    #expect(fallback.1.map { $0.path } == [["card", "vanity_url"]])
    let none = try decode(vanity: nil, domain: "not a host")
    #expect(none.0?.domain == nil && none.0?.url.host == "t.co")
  }
}
