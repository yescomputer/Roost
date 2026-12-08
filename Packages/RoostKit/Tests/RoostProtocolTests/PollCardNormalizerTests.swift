import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct PollCardNormalizerTests {
  @Test(arguments: [2, 3, 4])
  func selectedChoiceUsesAnExactBindingIdentity(choiceCount: Int) async throws {
    let card = try replacing(
      fixture(choiceCount: choiceCount), key: "selected_choice",
      with: string(String(choiceCount)))
    let result = try await normalize(card)
    let poll = try #require(preview(result).poll)
    #expect(poll.selectedChoiceID == "choice\(choiceCount)")
    #expect(poll.selectionIsValid == true)
    #expect(poll.api == "capi://passthrough/1")
    #expect(poll.name == "poll\(choiceCount)choice_text_only")
    #expect(result.issues.isEmpty)
  }

  @Test(arguments: ["0", "5", "01", " 1", "1,2", "choice1", ""])
  func invalidSelectionDoesNotMakeAPollVotable(_ selected: String) async throws {
    let result = try await normalize(
      replacing(
        fixture(), key: "selected_choice",
        with: string(selected)))
    let poll = try #require(preview(result).poll)
    #expect(poll.selectedChoiceID == nil && poll.selectionIsValid == false)
    #expect(!result.issues.isEmpty)
  }

  @Test func duplicateSelectionBindingIsNotTreatedAsAnUnvotedPoll() async throws {
    var card = try #require(fixture().objectValue)
    var legacy = try #require(card["legacy"]?.objectValue)
    var bindings = try #require(legacy["binding_values"]?.arrayValue)
    bindings += [binding("selected_choice", string("1")), binding("selected_choice", string("2"))]
    legacy["binding_values"] = .array(bindings)
    card["legacy"] = .object(legacy)
    let poll = try #require(preview(try await normalize(.object(card))).poll)
    #expect(poll.selectedChoiceID == nil && poll.selectionIsValid == false)
  }

  @Test func oldPollCacheWithoutSelectionFieldsStillDecodesAsReadOnly() throws {
    let bytes = Data(
      #"{"id":"card://synthetic","choices":[{"id":"choice1","label":"One"},{"id":"choice2","label":"Two"}],"countsAreFinal":false}"#
        .utf8)
    let poll = try JSONDecoder().decode(PostPoll.self, from: bytes)
    #expect(poll.selectedChoiceID == nil && poll.selectionIsValid == nil && poll.api == nil)
  }

  private func fixture(_ state: String = "open", choiceCount: Int = 2) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(
        forResource: "poll\(choiceCount)_" + state,
        withExtension: "json", subdirectory: "Fixtures/Cards"))
    return try #require(
      JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url)).at(["payload"]))
  }
  private func binding(_ key: String, _ value: JSONValue) -> JSONValue {
    .object(["key": .string(key), "value": value])
  }
  private func string(_ value: String) -> JSONValue {
    .object(["type": .string("STRING"), "string_value": .string(value)])
  }
  private func replacing(_ card: JSONValue, key: String, with value: JSONValue?) throws -> JSONValue
  {
    var outer = try #require(card.objectValue)
    var legacy = try #require(card.at(["legacy"])?.objectValue)
    var values = try #require(legacy["binding_values"]?.arrayValue).filter {
      $0.at(["key"]) != .string(key)
    }
    if let value { values.append(binding(key, value)) }
    legacy["binding_values"] = .array(values)
    outer["legacy"] = .object(legacy)
    return .object(outer)
  }
  private func preview(_ batch: NormalizedBatch) throws -> PostCard {
    guard case .value(let card) = batch.entities.posts.first?.card else {
      throw TestFailure.missingCard
    }
    return card
  }
  private enum TestFailure: Error { case missingCard }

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

  @Test(arguments: ["open", "closed"])
  func observedShapesDistinguishUnknownAndExplicitZeroVotes(state: String) async throws {
    let result = try await normalize(fixture(state))
    let card = try preview(result)
    let poll = try #require(card.poll)
    #expect(card.kind == .poll && card.url.absoluteString == "https://example.invalid/poll")
    #expect(card.title == nil && card.image == nil && card.summary == nil)
    #expect(poll.id == "card://synthetic-poll")
    #expect(poll.choices.map(\.id) == ["choice1", "choice2"])
    #expect(poll.choices.map(\.label) == ["A walk outside", "A quiet afternoon at home"])
    #expect(poll.choices.map(\.votes) == (state == "open" ? [nil, nil] : [0, 0]))
    #expect(poll.totalVotes == (state == "open" ? nil : 0))
    #expect(poll.countsAreFinal == (state == "closed"))
    #expect(poll.canPreviewResults == (state == "open_counts"))
    #expect(poll.durationMinutes == 5)
    #expect(poll.endsAt == ISO8601DateFormatter().date(from: "2026-10-02T08:00:00Z"))
    guard case .value(.plain(let text)) = result.entities.posts.first?.content else {
      Issue.record("Poll displaced caption")
      return
    }
    #expect(text.rawText == "The author's caption")
    #expect(result.issues.isEmpty)
  }

  @Test func absentOptionalBindingsStayUnknown() async throws {
    var raw = try fixture()
    for key in ["end_datetime_utc", "duration_minutes", "counts_are_final"] {
      raw = try replacing(raw, key: key, with: nil)
    }
    let result = try await normalize(raw)
    let poll = try #require(preview(result).poll)
    #expect(poll.endsAt == nil && poll.durationMinutes == nil && poll.countsAreFinal == nil)
    #expect(poll.totalVotes == nil && result.issues.isEmpty)
  }

  @Test func observedOneDayPollPreservesItsDurationAndDeadline() async throws {
    let result = try await normalize(fixture("day"))
    let poll = try #require(preview(result).poll)
    #expect(poll.durationMinutes == 1440)
    #expect(poll.endsAt == ISO8601DateFormatter().date(from: "2026-10-04T08:00:00Z"))
    #expect(poll.choices.map(\.votes) == [nil, nil] && poll.countsAreFinal == false)
    #expect(result.issues.isEmpty)
  }

  @Test(arguments: [3, 4], ["open", "open_counts", "closed"])
  func observedChoicesKeepAllBindingsAndOnlyExplicitCounts(choiceCount: Int, state: String)
    async throws
  {
    let result = try await normalize(fixture(state, choiceCount: choiceCount))
    let card = try preview(result)
    let poll = try #require(card.poll)
    #expect(card.kind == .poll && card.url.absoluteString == "https://example.invalid/poll")
    #expect(poll.choices.map(\.id) == (1...choiceCount).map { "choice\($0)" })
    #expect(
      poll.choices.map(\.label).elementsEqual(
        [
          "A walk outside", "A quiet afternoon at home", "Coffee with a friend", "A film at home",
        ].prefix(choiceCount)))
    #expect(
      poll.choices.map(\.votes) == [Int?](repeating: state == "open" ? nil : 0, count: choiceCount))
    #expect(poll.totalVotes == (state == "open" ? nil : 0))
    #expect(poll.countsAreFinal == (state == "closed"))
    #expect(poll.durationMinutes == 5)
    #expect(result.issues.isEmpty)
  }

  @Test(arguments: [3, 4])
  func lastChoiceCannotDisappearOrMasqueradeAsAnotherCardType(choiceCount: Int) async throws {
    let raw = try fixture(choiceCount: choiceCount)
    let last = "choice\(choiceCount)"
    let name = "poll\(choiceCount)choice_text_only"
    for invalid in [
      nil, string("  "), .object(["type": .string("BOOLEAN"), "boolean_value": .bool(true)]),
    ] {
      let card = try preview(await normalize(replacing(raw, key: last + "_label", with: invalid)))
      #expect(card.poll == nil && card.kind == .unknown(name))
      #expect(card.url.absoluteString == "https://example.invalid/poll")
    }
    for extra in ["choice\(choiceCount + 1)_label", "choice5_count"] {
      let card = try preview(await normalize(replacing(raw, key: extra, with: string("0"))))
      #expect(card.poll == nil && card.kind == .unknown(name))
    }
    let brokenCount = try replacing(raw, key: last + "_count", with: string("-1"))
    let parsed = try preview(await normalize(brokenCount))
    #expect(parsed.poll?.choices.count == choiceCount && parsed.poll?.totalVotes == nil)
    #expect(parsed.poll?.choices.last?.votes == nil)
  }

  @Test(arguments: [3, 4])
  func duplicateLastLabelDoesNotChooseAnOccurrence(choiceCount: Int) async throws {
    var outer = try #require(fixture(choiceCount: choiceCount).objectValue)
    var legacy = try #require(outer["legacy"]?.objectValue)
    var values = try #require(legacy["binding_values"]?.arrayValue)
    values.append(binding("choice\(choiceCount)_label", string("Conflicting last option")))
    for reversed in [false, true] {
      legacy["binding_values"] = .array(reversed ? values.reversed() : values)
      outer["legacy"] = .object(legacy)
      let result = try await normalize(.object(outer))
      #expect(try preview(result).poll == nil)
      #expect(result.issues.contains { $0.reason == .aliasConflict })
    }
  }

  @Test(arguments: ["-1", "1.5", " 0", "+1", "1e2", "", "999999999999999999999999"])
  func invalidCountersNeverBecomeZero(value: String) async throws {
    let raw = try replacing(fixture("closed"), key: "choice1_count", with: string(value))
    let result = try await normalize(raw)
    let poll = try #require(preview(result).poll)
    #expect(poll.choices.map(\.votes) == [nil, 0] && poll.totalVotes == nil)
    #expect(result.issues.contains { $0.path == ["card", "choice1_count"] })
  }

  @Test func typedBindingsAndExactUTCDateAreRequired() async throws {
    var raw = try replacing(fixture(), key: "counts_are_final", with: string("true"))
    raw = try replacing(raw, key: "duration_minutes", with: string("0"))
    raw = try replacing(
      raw, key: "choice1_count",
      with: .object([
        "type": .string("STRING"), "string_value": .integer(0),
      ]))
    for date in ["2026-02-30T08:00:00Z", "2026-10-02", "2026-10-02T08:00:00+00:00"] {
      let result = try await normalize(replacing(raw, key: "end_datetime_utc", with: string(date)))
      let poll = try #require(preview(result).poll)
      #expect(poll.endsAt == nil && poll.countsAreFinal == nil && poll.durationMinutes == nil)
      #expect(poll.choices.first?.votes == nil)
      #expect(result.issues.contains { $0.path == ["card", "end_datetime_utc"] })
    }
  }

  @Test func ambiguousLabelsKeepOnlySafeWebLinkRegardlessOfOrder() async throws {
    let malformed = binding("choice1_label", .null)
    for reversed in [false, true] {
      var raw = try #require(fixture().objectValue)
      var legacy = try #require(raw["legacy"]?.objectValue)
      var bindings = try #require(legacy["binding_values"]?.arrayValue)
      bindings.append(malformed)
      legacy["binding_values"] = .array(reversed ? bindings.reversed() : bindings)
      raw["legacy"] = .object(legacy)
      let result = try await normalize(.object(raw))
      let card = try preview(result)
      #expect(card.kind == .unknown("poll2choice_text_only") && card.poll == nil)
      #expect(card.url.absoluteString == "https://example.invalid/poll")
      #expect(result.issues.contains { $0.reason == .aliasConflict })
    }
  }

  @Test func unsafeWebDestinationNeverUsesCardURIOrAPI() async throws {
    for url in [
      "capi://passthrough/1", "card://synthetic-poll", "javascript:alert(1)",
      "https://user:secret@example.invalid/poll",
    ] {
      let raw = try replacing(fixture(), key: "card_url", with: string(url))
      let result = try await normalize(raw)
      #expect(result.entities.posts.first?.card == .missing)
    }
    let raw = try replacing(fixture(), key: "api", with: string("javascript:alert(1)"))
    #expect(try preview(await normalize(raw)).poll != nil)
  }

  @Test func malformedOrUnsupportedChoicesDoNotPretendToBeTwoChoices() async throws {
    for (key, value) in [
      ("choice1_label", string("  ")),
      ("choice2_label", string(String(repeating: "a", count: 4097))),
      ("choice3_label", string("Unobserved")),
    ] {
      let card = try preview(await normalize(replacing(fixture(), key: key, with: value)))
      #expect(card.poll == nil && card.kind == .unknown("poll2choice_text_only"))
    }
    var raw = try #require(fixture().objectValue)
    var legacy = try #require(raw["legacy"]?.objectValue)
    for name in ["poll5choice_text_only", "poll4choice_image", "poll4choice_video"] {
      legacy["name"] = .string(name)
      raw["legacy"] = .object(legacy)
      #expect(try await normalize(.object(raw)).entities.posts.first?.card == .missing)
    }
  }

  @Test func syntheticNonzeroCountsAndOverflowKeepExactMeaning() async throws {
    var raw = try replacing(fixture("closed"), key: "choice1_count", with: string("7"))
    raw = try replacing(raw, key: "choice2_count", with: string("3"))
    #expect(try preview(await normalize(raw)).poll?.totalVotes == 10)
    raw = try replacing(raw, key: "choice1_count", with: string(String(Int.max)))
    #expect(try preview(await normalize(raw)).poll?.totalVotes == nil)
  }

  @Test func oldCardArchivesWithoutPollStillDecode() throws {
    let card = PostCard(kind: .summary, url: try #require(URL(string: "https://example.invalid")))
    var object = try #require(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(card)) as? [String: Any])
    object.removeValue(forKey: "poll")
    let decoded = try JSONDecoder().decode(
      PostCard.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(decoded == card && decoded.poll == nil)
  }
}
