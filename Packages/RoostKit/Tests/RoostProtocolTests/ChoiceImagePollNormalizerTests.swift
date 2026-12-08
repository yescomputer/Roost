import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct ChoiceImagePollNormalizerTests {
  private let name = "1906814671912599552:poll_choice_images"
  private func string(_ text: String) -> JSONValue {
    .object(["type": .string("STRING"), "string_value": .string(text)])
  }
  private func image(
    _ suffix: String, width: JSONValue = .integer(420),
    url: String = "https://example.invalid/choice.jpg"
  ) -> JSONValue {
    .object([
      "type": .string("IMAGE"),
      "image_value": .object([
        "url": .string(url + suffix), "width": width, "height": .integer(420),
      ]),
    ])
  }
  private func bindings(count: Int = 2) -> [String: JSONValue] {
    var bindings: [String: JSONValue] = [
      "choice_count": string(String(count)), "card_url": string("https://example.invalid/poll"),
      "api": string("capi://passthrough/1"), "duration_minutes": string("1440"),
      "end_datetime_utc": string("2026-10-06T08:00:00Z"),
      "last_updated_datetime_utc": string("2026-10-05T08:00:00Z"),
      "counts_are_final": .object(["type": .string("BOOLEAN"), "boolean_value": .bool(false)]),
    ]
    for index in 1...4 { bindings["choice\(index)_count"] = string("0") }
    for index in 1...count {
      bindings["choice\(index)_label"] = string("Option \(index)")
      for suffix in ["", "_small", "_large", "_x_large", "_original"] {
        bindings["choice\(index)_image" + suffix] = image(suffix)
      }
      bindings["choice\(index)_image_color"] = .object(["type": .string("IMAGE_COLOR")])
    }
    return bindings
  }
  private func card(_ bindings: [String: JSONValue], extra: [JSONValue] = []) -> JSONValue {
    .object([
      "legacy": .object([
        "name": .string(name), "url": .string("card://synthetic-image-poll"),
        "binding_values": .array(
          bindings.sorted { $0.key < $1.key }.map {
            .object(["key": .string($0.key), "value": $0.value])
          } + extra),
      ])
    ])
  }
  private func normalize(_ card: JSONValue) async throws -> NormalizedBatch {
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
                  "tweet_results": .object([
                    "result": .object([
                      "__typename": .string("Tweet"), "rest_id": .string("synthetic-post"),
                      "details": .object(["full_text": .string("A quiet afternoon?")]),
                      "card": card,
                    ])
                  ]),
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
        direction: .refresh, responseRevision: "choice-images"))
  }
  private func poll(_ result: NormalizedBatch) throws -> PostPoll {
    guard case .value(let card) = result.entities.posts.first?.card else {
      throw TestFailure.missingCard
    }
    return try #require(card.poll)
  }
  private func optionalPoll(_ result: NormalizedBatch) -> PostPoll? {
    guard case .value(let card) = result.entities.posts.first?.card else { return nil }
    return card.poll
  }
  private enum TestFailure: Error { case missingCard }

  @Test func independentlyObservedCardShapeKeepsTwoImageChoicesAndUnselectedState() async throws {
    let url = try #require(
      Bundle.module.url(
        forResource: "choice-images-observed-shape", withExtension: "json", subdirectory: "Fixtures"
      ))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["provenance"]) == .string("synthetic"))
    let result = try await normalize(#require(fixture.at(["payload"])))
    let poll = try poll(result)
    #expect(poll.isChoiceImagePoll && poll.name == name)
    #expect(poll.choices.map(\.id) == ["choice1", "choice2"])
    #expect(poll.choices.map(\.label) == ["Synthetic choice1_label", "Synthetic choice2_label"])
    #expect(poll.choices.map(\.votes) == [0, 0] && poll.totalVotes == 0)
    #expect(poll.durationMinutes == 1440 && poll.countsAreFinal == false)
    for (index, choice) in poll.choices.enumerated() {
      #expect(
        choice.image?.url.absoluteString
          == "https://example.invalid/choice\(index + 1)_image_large.jpg")
      #expect(choice.image?.width == 420 && choice.image?.height == 420)
    }
    #expect(poll.selectedChoiceID == nil && poll.selectionIsValid == true)
    #expect(result.issues.isEmpty)
  }

  @Test(arguments: [2, 3, 4])
  func countBindingPreservesExactlyTheChoicesAndSafeImages(count: Int) async throws {
    let result = try await normalize(card(bindings(count: count)))
    let poll = try poll(result)
    #expect(poll.name == name && poll.isChoiceImagePoll)
    #expect(poll.choices.map(\.id) == (1...count).map { "choice\($0)" })
    #expect(poll.choices.map(\.label) == (1...count).map { "Option \($0)" })
    #expect(poll.choices.map(\.votes) == Array(repeating: 0, count: count))
    #expect(poll.totalVotes == 0 && poll.durationMinutes == 1440 && poll.countsAreFinal == false)
    #expect(poll.endsAt == ISO8601DateFormatter().date(from: "2026-10-06T08:00:00Z"))
    for choice in poll.choices {
      #expect(choice.image?.url.absoluteString == "https://example.invalid/choice.jpg_large")
      #expect(choice.image?.width == 420 && choice.image?.height == 420 && choice.image?.alt == nil)
    }
    #expect(poll.selectedChoiceID == nil && poll.selectionIsValid == true)
    #expect(result.issues.isEmpty)
  }

  @Test func unsafePreferredVariantUsesOnlyASafeFallback() async throws {
    for url in [
      "http://example.invalid/", "javascript:alert(1)", "https://user:secret@example.invalid/",
      "https://example.invalid/with space",
    ] {
      var values = bindings()
      values["choice1_image_large"] = image("", url: url)
      let result = try await normalize(card(values))
      #expect(
        try poll(result).choices.first?.image?.url.absoluteString
          == "https://example.invalid/choice.jpg_x_large")
      #expect(result.issues.contains { $0.path == ["card", "choice1_image_large"] })
    }
  }

  @Test func malformedOrColorOnlyImagesDoNotBecomeOrdinaryTextPolls() async throws {
    for bad in [JSONValue.integer(0), .integer(-1), .integer(32769), .string("420")] {
      var values = bindings()
      for suffix in ["", "_small", "_large", "_x_large", "_original"] {
        values["choice1_image" + suffix] = image(suffix, width: bad)
      }
      #expect(try optionalPoll(await normalize(card(values))) == nil)
    }
    var values = bindings()
    for suffix in ["", "_small", "_large", "_x_large", "_original"] {
      values.removeValue(forKey: "choice1_image" + suffix)
    }
    #expect(try optionalPoll(await normalize(card(values))) == nil)
  }

  @Test func ambiguousCountLabelsAndImagesAreNeverTruncatedOrChosenByOrder() async throws {
    for count in ["", "1", "5", "02", " 2", "2.0"] {
      var values = bindings()
      values["choice_count"] = string(count)
      #expect(try await normalize(card(values)).entities.posts.first?.card == .missing)
    }
    for key in ["choice3_label", "choice3_image", "choice5_count"] {
      var values = bindings()
      values[key] = key.hasSuffix("image") ? image("") : string("Conflicting extra")
      #expect(try optionalPoll(await normalize(card(values))) == nil)
    }
    for key in ["choice_count", "choice2_label", "choice1_image_large", "choice4_count"] {
      let extra: JSONValue = .object(["key": .string(key), "value": .null])
      let result = try await normalize(card(bindings(), extra: [extra]))
      #expect(result.entities.posts.first?.card == .missing)
      #expect(result.issues.contains { $0.reason == .aliasConflict })
    }
    var values = bindings()
    values.removeValue(forKey: "choice2_label")
    #expect(try optionalPoll(await normalize(card(values))) == nil)
  }

  @Test func observedImageSelectionBindsStableChoiceAndSurvivesSameCardRefresh() async throws {
    var values = bindings()
    values["selected_choice"] = string("1")
    let poll = try poll(await normalize(card(values)))
    #expect(poll.selectedChoiceID == "choice1" && poll.selectionIsValid == true)
    let fresh = try self.poll(await normalize(card(bindings())))
    #expect(fresh.preservingSelection(from: poll).selectedChoiceID == "choice1")
    var different = bindings()
    different["choice1_image_large"] = image("", url: "https://example.invalid/changed.png")
    #expect(
      try self.poll(await normalize(card(different))).preservingSelection(from: poll)
        .selectedChoiceID == nil)
  }

  @Test(arguments: ["0", "3", "01", "", " 1", "1.0"])
  func malformedImageSelectionIsUnknownAndCannotBecomeAnUnvotedCard(_ selected: String)
    async throws
  {
    var values = bindings()
    values["selected_choice"] = string(selected)
    let result = try await normalize(card(values))
    let poll = try poll(result)
    #expect(poll.selectedChoiceID == nil && poll.selectionIsValid == false)
    #expect(result.issues.contains { $0.path == ["card", "selected_choice"] })
  }

  @Test func imageChoicesRoundTripAndOldTextChoicesDecodeWithoutImages() throws {
    let image = PostCard.Image(
      url: try #require(URL(string: "https://example.invalid/choice.jpg")), width: 420, height: 420,
      alt: nil)
    let poll = PostPoll(
      id: "card://synthetic",
      choices: [
        .init(id: "choice1", label: "One", votes: 0, image: image),
        .init(id: "choice2", label: "Two", votes: nil, image: image),
      ], name: name)
    #expect(try JSONDecoder().decode(PostPoll.self, from: JSONEncoder().encode(poll)) == poll)
    let old = Data(
      #"{"id":"card://synthetic","choices":[{"id":"choice1","label":"One","votes":0},{"id":"choice2","label":"Two"}]}"#
        .utf8)
    let decoded = try JSONDecoder().decode(PostPoll.self, from: old)
    #expect(decoded.choices.allSatisfy { $0.image == nil } && !decoded.isChoiceImagePoll)
  }
}
