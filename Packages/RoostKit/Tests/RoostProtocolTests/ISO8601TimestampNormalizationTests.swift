import Foundation
import RoostDomain
import RoostIdentity
import RoostText
import Testing

@testable import RoostProtocol

struct ISO8601TimestampNormalizationTests {
  @Test func isoDateParserMatchesFreshFoundationFormattersAcrossValidAndBoundaryInputs() {
    let inputs = [
      "1970-01-01T00:00:00Z",
      "2000-02-29T00:00:00Z",
      "2024-02-29T23:59:59Z",
      "2026-10-02T08:00:00Z",
      "9999-12-31T23:59:59Z",
      "2001-01-01T00:00:00.000Z",
      "2001-01-01T00:00:00.1Z",
      "2001-01-01T00:00:00.125Z",
      "2026-10-02T08:00:00.123Z",
      "2026-10-02T08:00:00.123456Z",
      "2026-10-02T08:00:00+00:00",
      "2026-10-02T08:00:00+09:00",
      "2026-10-02T08:00:00-05:30",
      "2026-10-02T08:00:00.5+02:00",
      "1969-12-31T23:59:59Z",
      "1960-06-15T12:30:45Z",
      "2026-02-29T00:00:00Z",
      "2026-02-30T08:00:00Z",
      "2026-04-31T08:00:00Z",
      "2100-02-29T00:00:00Z",
      "2026-10-02T24:00:00Z",
      "2026-10-02T08:00:60Z",
      "2026-10-02t08:00:00Z",
      "2026-10-02T08:00:00z",
      "2026-10-02 08:00:00Z",
      "2026-10-02",
      " 2026-10-02T08:00:00Z",
      "2026-10-02T08:00:00Z ",
      "",
      "garbage",
    ]
    var parser = NormalizationISO8601DateParser()
    for text in inputs {
      #expect(parser.parse(text) == referenceISO8601(text))
      #expect(parser.parseStrictUTCSeconds(text) == referenceStrictUTCSeconds(text))
    }
    // Re-run in reversed order on the same parser instance to confirm no sticky state.
    for text in inputs.reversed() {
      #expect(parser.parse(text) == referenceISO8601(text))
      #expect(parser.parseStrictUTCSeconds(text) == referenceStrictUTCSeconds(text))
    }
  }

  @Test func notificationTimestampPreservesFormatsRangesAndInvalidDiagnosticsAcrossOneState() throws
  {
    var state = try makeState()
    #expect(state.notificationTimestamp(nil, owner: "nil") == nil)
    #expect(state.notificationTimestamp(.null, owner: "null") == nil)
    #expect(state.issues.isEmpty)

    let validCases: [(owner: String, raw: JSONValue, expected: Date)] = [
      (
        "utc-sec", .string("2026-10-02T08:00:00Z"),
        try #require(referenceISO8601("2026-10-02T08:00:00Z"))
      ),
      (
        "utc-frac", .string("2026-10-02T08:00:00.123Z"),
        try #require(referenceISO8601("2026-10-02T08:00:00.123Z"))
      ),
      (
        "offset-sec", .string("2026-10-02T17:00:00+09:00"),
        try #require(referenceISO8601("2026-10-02T17:00:00+09:00"))
      ),
      (
        "offset-frac", .string("2026-10-02T02:30:00.5-05:30"),
        try #require(referenceISO8601("2026-10-02T02:30:00.5-05:30"))
      ),
      (
        "pre-epoch", .string("1969-12-31T23:59:59Z"),
        try #require(referenceISO8601("1969-12-31T23:59:59Z"))
      ),
      ("int-min", .integer(1), Date(timeIntervalSince1970: 0.001)),
      (
        "int-max", .integer(253_402_300_799_000),
        Date(timeIntervalSince1970: 253_402_300_799)
      ),
      ("str-ms", .string("1760000000000"), Date(timeIntervalSince1970: 1_760_000_000)),
      (
        "str-max", .string("253402300799000"),
        Date(timeIntervalSince1970: 253_402_300_799)
      ),
    ]
    for item in validCases {
      #expect(state.notificationTimestamp(item.raw, owner: item.owner) == item.expected)
    }
    #expect(state.issues.isEmpty)

    // Some Foundation versions normalize dates such as February 30 instead of rejecting them.
    var edge = try makeState()
    let normalized = "2026-02-30T08:00:00Z"
    let expected = referenceISO8601(normalized)
    #expect(edge.notificationTimestamp(.string(normalized), owner: "feb") == expected)
    #expect(edge.issues.count == (expected == nil ? 1 : 0))

    let invalidCases: [(owner: String, raw: JSONValue)] = [
      ("malformed-day", .string("2026-02-XXT08:00:00Z")),
      ("lower-t", .string("2026-10-02t08:00:00Z")),
      ("date-only", .string("2026-10-02")),
      ("zero-str", .string("0")),
      ("zero-int", .integer(0)),
      ("neg-int", .integer(-1)),
      ("over-int", .integer(253_402_300_799_001)),
      ("over-str", .string("253402300799001")),
      ("empty", .string("")),
      ("bool", .bool(true)),
    ]
    for item in invalidCases {
      #expect(state.notificationTimestamp(item.raw, owner: item.owner) == nil)
    }
    #expect(
      state.issues
        == invalidCases.map { DecodeIssue(path: [$0.owner, "timestamp_ms"], reason: .invalidItem) })
  }

  @Test func unsentListReusesISO8601ParsingWithExactKeyPriorityAndFallbacks() throws {
    let rows: [JSONValue] = [
      draftRow("SYNTHETIC-sec", metadata: ["updated_at": .string("2026-10-02T08:00:00Z")]),
      draftRow("SYNTHETIC-frac", metadata: ["updated_at": .string("2026-10-02T08:00:00.123Z")]),
      draftRow("SYNTHETIC-offset", metadata: ["created_at": .string("2026-10-02T17:00:00+09:00")]),
      draftRow("SYNTHETIC-pre", metadata: ["created_at": .string("1969-12-31T23:59:59Z")]),
      draftRow(
        "SYNTHETIC-priority",
        metadata: [
          "updated_at_ms": .integer(1_760_000_000_000),
          "updated_at": .string("2026-10-02T08:00:00Z"),
        ]),
      draftRow(
        "SYNTHETIC-ms-oor-fallback",
        metadata: [
          "updated_at_ms": .integer(253_402_300_799_001),
          "updated_at": .string("2026-10-02T08:00:00Z"),
        ]),
      draftRow(
        "SYNTHETIC-ms-string",
        metadata: ["updated_at_ms": .string("2026-10-02T08:00:00.125Z")]),
      draftRow(
        "SYNTHETIC-non-ms-int-ignored",
        metadata: [
          "updated_at": .integer(1_760_000_000_000),
          "created_at_ms": .integer(1_760_000_100_000),
        ]),
      draftRow(
        "SYNTHETIC-bad-updated-fallback",
        metadata: [
          "updated_at": .string("2026-02-XXT08:00:00Z"),
          "created_at": .string("2026-10-02T08:00:00Z"),
        ]),
      draftRow(
        "SYNTHETIC-all-invalid",
        metadata: [
          "updated_at_ms": .integer(0),
          "updated_at": .string("not-a-date"),
          "created_at_ms": .integer(-1),
          "created_at": .string("2026-04-XXT00:00:00Z"),
        ]),
    ]
    let payload: JSONValue = .object([
      "data": .object([
        "viewer": .object([
          "draft_list": .object(["response_data": .array(rows)])
        ])
      ])
    ])
    let parsed = try UnsentNormalizer.list(payload, kind: .draft)
    #expect(parsed.count == rows.count)
    #expect(parsed[0].savedAt == referenceISO8601("2026-10-02T08:00:00Z"))
    #expect(parsed[1].savedAt == referenceISO8601("2026-10-02T08:00:00.123Z"))
    #expect(parsed[2].savedAt == referenceISO8601("2026-10-02T17:00:00+09:00"))
    #expect(parsed[3].savedAt == referenceISO8601("1969-12-31T23:59:59Z"))
    #expect(parsed[4].savedAt == Date(timeIntervalSince1970: 1_760_000_000))
    #expect(parsed[5].savedAt == referenceISO8601("2026-10-02T08:00:00Z"))
    #expect(parsed[6].savedAt == referenceISO8601("2026-10-02T08:00:00.125Z"))
    #expect(parsed[7].savedAt == Date(timeIntervalSince1970: 1_760_000_100))
    #expect(parsed[8].savedAt == referenceISO8601("2026-10-02T08:00:00Z"))
    #expect(parsed[9].savedAt == nil)
  }

  @Test func pollCardReusesStrictUTCSecondsValidationAcrossMultiplePollsInOneBatch() async throws {
    let deadlines = [
      "2026-10-02T08:00:00Z",
      "2024-02-29T23:59:59Z",
      "1969-12-31T23:59:59Z",
      "2026-02-30T08:00:00Z",
      "2026-10-02T08:00:00.000Z",
      "2026-10-02T08:00:00+00:00",
      "2026-10-02T08:00:00z",
      "2026-10-02t08:00:00Z",
      "2026-10-02T24:00:00Z",
    ]
    let entries: [JSONValue] = deadlines.enumerated().map { index, deadline in
      let card: JSONValue = .object([
        "legacy": .object([
          "name": .string("poll2choice_text_only"),
          "url": .string("card://SYNTHETIC-poll-\(index)"),
          "binding_values": .array([
            binding("card_url", "https://example.invalid/poll/\(index)"),
            binding("choice1_label", "Option A"),
            binding("choice2_label", "Option B"),
            binding("end_datetime_utc", deadline),
          ]),
        ])
      ])
      return .object([
        "entry_id": .string("SYNTHETIC-poll-entry-\(index)"),
        "sort_index": .string(String(100 - index)),
        "content": .object([
          "__typename": .string("TimelineTimelineItem"),
          "content": .object([
            "__typename": .string("TimelineTweet"),
            "tweet_results": .object([
              "result": .object([
                "__typename": .string("Tweet"),
                "rest_id": .string("SYNTHETIC-poll-post-\(index)"),
                "details": .object(["full_text": .string("SYNTHETIC poll caption")]),
                "card": card,
              ])
            ]),
          ]),
        ]),
      ])
    }
    let response: JSONValue = .object([
      "instructions": .array([
        .object(["type": .string("TimelineAddEntries"), "entries": .array(entries)])
      ])
    ])
    let batch = try await TimelineNormalizer.normalize(
      response,
      profile: NormalizationProfile(
        name: "SYNTHETIC-polls", version: 1, timelinePath: [], indexUnit: .utf16),
      context: NormalizationContext(
        query: QueryIdentity(account: AccountID(userID: "SYNTHETIC-owner"), timeline: .home),
        direction: .refresh, responseRevision: "SYNTHETIC-polls-1"))

    #expect(batch.entities.posts.count == deadlines.count)
    var expectedInvalidCount = 0
    for (index, deadline) in deadlines.enumerated() {
      let expected = referenceStrictUTCSeconds(deadline)
      if expected == nil { expectedInvalidCount += 1 }
      guard case .value(let card) = batch.entities.posts[index].card, let poll = card.poll else {
        Issue.record("Expected poll card at index \(index)")
        continue
      }
      #expect(poll.endsAt == expected)
    }
    #expect(
      batch.issues
        == Array(
          repeating: DecodeIssue(path: ["card", "end_datetime_utc"], reason: .invalidItem),
          count: expectedInvalidCount))
  }

  @Test func notificationActorsDeduplicatesInFirstSeenOrderWhileKeepingAllUserPatches() throws {
    var state = try makeState()
    var rawActors: [JSONValue] = []
    let uniqueCount = 40
    for round in 0..<3 {
      for index in 0..<uniqueCount {
        let id = "SYNTHETIC-actor-\(index)"
        rawActors.append(
          .object([
            "user_results": .object([
              "result": .object([
                "__typename": .string("User"),
                "rest_id": .string(id),
                "core": .object(["name": .string("Actor \(index) r\(round)")]),
              ])
            ])
          ]))
      }
    }
    rawActors.append(.object(["unexpected": .string("skipped")]))

    let actors = state.notificationActors(.array(rawActors), owner: "SYNTHETIC-group")
    let expectedIDs = (0..<uniqueCount).map { UserIdentity(userID: "SYNTHETIC-actor-\($0)") }
    #expect(actors == expectedIDs)
    #expect(state.entities.users.count == uniqueCount * 3)
    #expect(state.entities.relationships.count == uniqueCount * 3)
    #expect(state.entities.users.last?.name == .value("Actor \(uniqueCount - 1) r2"))
    #expect(state.issues.isEmpty)

    var bounded = try makeState(maximumEntries: 5)
    let limited = bounded.notificationActors(.array(rawActors), owner: "SYNTHETIC-bounded")
    #expect(limited == Array(expectedIDs.prefix(5)))
    #expect(bounded.entities.users.count == 5)
    #expect(
      bounded.issues
        == [
          DecodeIssue(
            path: ["SYNTHETIC-bounded", "template", "from_users"], reason: .budgetExceeded)
        ])
  }

  private func makeState(maximumEntries: Int = 10_000) throws -> NormalizationState {
    NormalizationState(
      profile: try NormalizationProfile(
        name: "SYNTHETIC-iso", version: 1, timelinePath: [], indexUnit: .unicodeScalar,
        maximumEntries: maximumEntries),
      context: NormalizationContext(
        query: QueryIdentity(
          account: AccountID(userID: "SYNTHETIC-reader"), timeline: .notifications),
        direction: .refresh, responseRevision: "SYNTHETIC-iso-1"))
  }

  private func referenceISO8601(_ text: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = formatter.date(from: text) { return date }
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: text)
  }

  private func referenceStrictUTCSeconds(_ text: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    guard text.utf8.count == 20, let date = formatter.date(from: text),
      formatter.string(from: date) == text
    else { return nil }
    return date
  }

  private func binding(_ key: String, _ value: String) -> JSONValue {
    .object([
      "key": .string(key),
      "value": .object(["type": .string("STRING"), "string_value": .string(value)]),
    ])
  }

  private func draftRow(_ id: String, metadata: [String: JSONValue]) -> JSONValue {
    var body = UnsentContent.text("SYNTHETIC body").fields
    body["type"] = .string("PostTweetRequest")
    var row: [String: JSONValue] = [
      "rest_id": .string(id),
      "tweet_create_request": .object(body),
    ]
    row.merge(metadata) { _, newest in newest }
    return .object(row)
  }
}
