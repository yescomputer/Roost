import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct CardNormalizerTests {
  private func binding(_ key: String, _ text: String) -> JSONValue {
    .object([
      "key": .string(key),
      "value": .object(["type": .string("STRING"), "string_value": .string(text)]),
    ])
  }
  private func card(
    name: String = "summary", url: String = "https://example.invalid/page",
    bindings: [JSONValue] = []
  ) -> JSONValue {
    .object([
      "legacy": .object([
        "name": .string(name), "url": .string(url), "binding_values": .array(bindings),
      ])
    ])
  }
  private func normalize(_ card: JSONValue?) async throws -> NormalizedBatch {
    var post: [String: JSONValue] = [
      "__typename": .string("Tweet"), "rest_id": .string("synthetic-post"),
      "details": .object(["full_text": .string("The author's caption")]),
    ]
    post["card"] = card
    let response: JSONValue = .object([
      "instructions": .array([
        .object([
          "type": .string("TimelineAddEntries"),
          "entries": .array([
            .object([
              "entry_id": .string("synthetic-row"), "sort_index": .string("1"),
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
    return try await TimelineNormalizer.normalize(
      response,
      profile: NormalizationProfile(name: "card", version: 1, timelinePath: [], indexUnit: .utf16),
      context: NormalizationContext(
        query: QueryIdentity(account: AccountID(userID: "synthetic-owner"), timeline: .home),
        direction: .refresh, responseRevision: "card-1"))
  }

  @Test(arguments: ["summary", "summary_large_image"])
  func capturedShapesKeepPreviewAndCaption(name: String) async throws {
    let file = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/Cards"))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: file))
    let result = try await normalize(fixture.at(["payload"]))
    let post = try #require(result.entities.posts.first)
    guard case .value(let preview) = post.card, case .value(.plain(let caption)) = post.content
    else {
      Issue.record("Missing card or caption")
      return
    }
    #expect(caption.rawText == "The author's caption")
    #expect(preview.kind == (name == "summary" ? .summary : .summaryLargeImage))
    #expect(preview.url.absoluteString == "https://example.invalid/cards/walk")
    #expect(preview.title == "A walk beside the water")
    #expect(preview.summary == "Notes from a quiet afternoon outside.")
    #expect(preview.image?.url.host == "example.invalid")
    #expect(preview.image?.width != nil && preview.image?.height != nil)
    #expect(result.issues.isEmpty)
  }

  @Test func missingNullAndIDOnlyCardsDoNotInventPreviews() async throws {
    #expect(try await normalize(nil).entities.posts.first?.card == .missing)
    #expect(try await normalize(.null).entities.posts.first?.card == .null)
    #expect(
      try await normalize(.object(["legacy": .null])).entities.posts.first?.card == .null)
    let stub = try await normalize(.object(["rest_id": .string("synthetic-card")]))
    #expect(stub.entities.posts.first?.card == .missing && stub.issues.isEmpty)
  }

  @Test func unknownCardsOnlyKeepSafeLinkAndRawType() async throws {
    let result = try await normalize(
      card(name: "future_unsupported_card", bindings: [binding("title", "Ignored title")]))
    guard case .value(let preview) = result.entities.posts.first?.card else {
      Issue.record("Missing unknown-card link")
      return
    }
    #expect(preview.kind == .unknown("future_unsupported_card"))
    #expect(preview.url.absoluteString == "https://example.invalid/page")
    #expect(preview.title == nil && preview.summary == nil && preview.image == nil)
    #expect(result.issues.map(\.reason) == [.unknownType])
  }

  @Test(arguments: [
    "javascript:alert(1)", "file:///tmp/example", "roost://post?id=1", "/relative",
    "https://owner:secret@example.invalid/page",
  ])
  func unsafeDestinationsDropOnlyTheCard(url: String) async throws {
    let result = try await normalize(card(url: url))
    let post = try #require(result.entities.posts.first)
    #expect(post.card == .missing)
    guard case .value(.plain(let caption)) = post.content else {
      Issue.record("Caption lost with malformed card")
      return
    }
    #expect(caption.rawText == "The author's caption")
    #expect(result.issues.map(\.path) == [["card", "url"]])
  }

  @Test func destinationNeverComesFromDisplayDomainAndConflictsAreReported() async throws {
    let result = try await normalize(
      card(bindings: [
        binding("domain", "different.invalid"), binding("vanity_url", "https://different.invalid"),
        binding("card_url", "https://different.invalid"), binding("title", "Display title"),
      ]))
    guard case .value(let preview) = result.entities.posts.first?.card else {
      Issue.record("Missing link")
      return
    }
    #expect(preview.url.absoluteString == "https://example.invalid/page")
    #expect(preview.title == "Display title")
    #expect(result.issues.map(\.reason) == [.aliasConflict])
  }

  @Test func duplicatesAndWrongTypesCannotWinByArrayOrder() async throws {
    let values = [
      binding("title", "First"), binding("title", "Second"), binding("title", "Third"),
      .object(["key": .string("description"), "value": .object(["type": .string("IMAGE")])]),
    ]
    for bindings in [values, values.reversed()] {
      let result = try await normalize(card(bindings: Array(bindings)))
      guard case .value(let preview) = result.entities.posts.first?.card else {
        Issue.record("Missing safe link")
        return
      }
      #expect(preview.title == nil && preview.summary == nil)
      #expect(result.issues.contains { $0.reason == .aliasConflict })
      #expect(result.issues.contains { $0.reason == .invalidItem })
    }
  }

  @Test func malformedDuplicateValuesCannotPreserveAnotherOccurrence() async throws {
    let valid = binding("title", "Ambiguous title")
    let malformed: [JSONValue] = [
      .object(["key": .string("title")]),
      .object(["key": .string("title"), "value": .null]),
      .object(["key": .string("title"), "value": .string("Not a binding object")]),
    ]
    for invalid in malformed {
      for values in [[invalid, valid], [valid, invalid], [invalid, valid, valid]] {
        let result = try await normalize(card(bindings: values))
        guard case .value(let preview) = result.entities.posts.first?.card else {
          Issue.record("Duplicate preview field removed the safe link")
          return
        }
        #expect(preview.title == nil)
        #expect(preview.url.absoluteString == "https://example.invalid/page")
        #expect(result.issues.contains { $0.reason == .aliasConflict })
      }
    }
  }

  @Test func missingImagesAndOversizedBindingsKeepTheLink() async throws {
    let noImage = try await normalize(
      card(name: "summary_large_image", bindings: [binding("title", "Title")]))
    guard case .value(let preview) = noImage.entities.posts.first?.card else {
      Issue.record("Image incorrectly required")
      return
    }
    #expect(preview.image == nil && preview.title == "Title" && noImage.issues.isEmpty)
    let oversized = try await normalize(
      card(bindings: Array(repeating: binding("title", "Title"), count: 129)))
    #expect(oversized.issues.map(\.reason) == [.budgetExceeded])
    guard case .value(let link) = oversized.entities.posts.first?.card else {
      Issue.record("Safe link lost at binding budget")
      return
    }
    #expect(link.title == nil && link.url == preview.url)
  }

  @Test func invalidImageFallsBackWithoutInventingDimensions() async throws {
    let result = try await normalize(
      card(
        name: "summary_large_image",
        bindings: [
          .object([
            "key": .string("summary_photo_image_large"),
            "value": .object([
              "type": .string("IMAGE"),
              "image_value": .object(["url": .string("http://example.invalid/insecure.jpg")]),
            ]),
          ]),
          .object([
            "key": .string("thumbnail_image"),
            "value": .object([
              "type": .string("IMAGE"),
              "image_value": .object([
                "url": .string("https://example.invalid/thumbnail.jpg"), "width": .integer(-1),
                "alt": .string("A quiet path"),
              ]),
            ]),
          ]),
        ]))
    guard case .value(let preview) = result.entities.posts.first?.card else {
      Issue.record("Missing card")
      return
    }
    #expect(preview.image?.url.absoluteString == "https://example.invalid/thumbnail.jpg")
    #expect(preview.image?.width == nil && preview.image?.height == nil)
    #expect(preview.image?.alt == "A quiet path")
    #expect(result.issues.count == 2)
  }

  @Test func audioSpaceAndBroadcastCardsNormalizeTargetIDsAndSafePreviews() async throws {
    let spaceResult = try await normalize(
      card(
        name: "3691233323:audiospace",
        url: "https://x.com/i/spaces/1vOGwMNP",
        bindings: [
          binding("id", "1vOGwMNP"),
          binding("title", "Swift 6 Concurrency Office Hours"),
        ]))
    guard case .value(let spaceCard) = spaceResult.entities.posts.first?.card else {
      Issue.record("Missing audioSpace card")
      return
    }
    #expect(spaceCard.kind == .audioSpace)
    #expect(spaceCard.targetID == "1vOGwMNP")
    #expect(spaceCard.title == "Swift 6 Concurrency Office Hours")
    #expect(spaceResult.issues.isEmpty)

    let broadcastResult = try await normalize(
      card(
        name: "745291183405076480:broadcast",
        url: "https://x.com/i/broadcasts/1ZkJzQWP",
        bindings: [
          binding("broadcast_id", "1ZkJzQWP"),
          binding("broadcast_title", "Live Architecture Walkthrough"),
          .object([
            "key": .string("broadcast_thumbnail_large"),
            "value": .object([
              "type": .string("IMAGE"),
              "image_value": .object([
                "url": .string("https://example.invalid/broadcast.jpg"),
                "width": .integer(1280),
                "height": .integer(720),
              ]),
            ]),
          ]),
        ]))
    guard case .value(let broadcastCard) = broadcastResult.entities.posts.first?.card else {
      Issue.record("Missing broadcast card")
      return
    }
    #expect(broadcastCard.kind == .broadcast)
    #expect(broadcastCard.targetID == "1ZkJzQWP")
    #expect(broadcastCard.title == "Live Architecture Walkthrough")
    #expect(broadcastCard.image?.width == 1280 && broadcastCard.image?.height == 720)
    #expect(broadcastResult.issues.isEmpty)
  }
}
