import Foundation
import RoostDomain
import RoostIdentity
import RoostText
import Testing

@testable import RoostProtocol

struct NormalizationPickAndDateTests {
  @Test func pickMatchesReferenceAcrossPriorityNullMissingAndConflictOrder() throws {
    let paths = [["core", "name"], ["legacy", "name"], ["name"]]
    let cases: [(JSONValue, Bool, JSONValue?, [String]?)] = [
      (.object([:]), true, nil, nil),
      (.object(["name": .string("top")]), true, .string("top"), nil),
      (
        .object([
          "core": .object(["name": .string("modern")]),
          "legacy": .object(["name": .string("modern")]),
          "name": .string("modern"),
        ]),
        true, .string("modern"), nil
      ),
      (
        .object([
          "core": .object(["name": .string("modern")]),
          "legacy": .object(["name": .string("old")]),
          "name": .string("older"),
        ]),
        true, .string("modern"), ["core", "name"]
      ),
      (
        .object([
          "core": .object(["name": .string("modern")]),
          "legacy": .object(["name": .string("modern")]),
          "name": .string("older"),
        ]),
        true, .string("modern"), ["core", "name"]
      ),
      (
        .object([
          "legacy": .object(["name": .string("mid")]),
          "name": .string("low"),
        ]),
        true, .string("mid"), ["legacy", "name"]
      ),
      (
        .object([
          "core": .object(["name": .null]),
          "legacy": .object(["name": .string("old")]),
        ]),
        true, .null, ["core", "name"]
      ),
      (
        .object([
          "core": .object(["name": .null]),
          "legacy": .object(["name": .null]),
        ]),
        true, .null, nil
      ),
      (
        .object([
          "core": .null,
          "legacy": .object(["name": .string("old")]),
        ]),
        true, .null, ["core", "name"]
      ),
      (
        .object([
          "core": .object(["name": .string("modern")]),
          "legacy": .object(["name": .null]),
        ]),
        true, .string("modern"), ["core", "name"]
      ),
      (
        .object([
          "core": .object(["name": .string("modern")]),
          "legacy": .object(["name": .string("old")]),
        ]),
        false, .string("modern"), nil
      ),
    ]

    var state = try makeState()
    var expectedIssues: [DecodeIssue] = []
    for (input, diagnose, expectedValue, expectedConflictPath) in cases {
      let beforeCount = state.issues.count
      let actual = state.pick(input, paths, diagnoseConflict: diagnose)
      let reference = referencePick(input, paths, diagnoseConflict: diagnose)
      #expect(actual == reference.value)
      #expect(actual == expectedValue)
      if let conflictPath = expectedConflictPath {
        expectedIssues.append(DecodeIssue(path: conflictPath, reason: .aliasConflict))
      }
      #expect(reference.conflictPath == expectedConflictPath)
      let emitted = Array(state.issues.dropFirst(beforeCount))
      let expectedEmitted =
        expectedConflictPath.map {
          [DecodeIssue(path: $0, reason: .aliasConflict)]
        } ?? []
      #expect(emitted == expectedEmitted)
    }
    #expect(state.issues == expectedIssues)
  }

  @Test func dateParserMatchesReferenceFormatterAcrossFormatsLeapYearsOffsetsAndInvalidInputs() {
    let reference = referenceDateFormatter()
    let canonicalValid = [
      // Canonical UTC across all weekdays, months and boundary instants.
      "Thu Jan 01 00:00:00 +0000 1970",
      "Sun Feb 01 01:02:03 +0000 2026",
      "Tue Mar 03 04:05:06 +0000 2026",
      "Wed Apr 15 07:08:09 +0000 2026",
      "Fri May 29 10:11:12 +0000 2026",
      "Sat Jun 20 13:14:15 +0000 2026",
      "Mon Jul 06 16:17:18 +0000 2026",
      "Thu Aug 27 19:20:21 +0000 2026",
      "Tue Sep 22 22:23:24 +0000 2026",
      "Mon Oct 05 12:00:00 +0000 2026",
      "Mon Oct 05 23:59:59 +0000 2026",
      "Sun Nov 15 08:30:45 +0000 2026",
      "Sat Dec 12 14:21:10 +0000 2026",
      "Fri Dec 31 23:59:59 +0000 9999",
      // Valid leap-year and century dates.
      "Tue Feb 29 12:00:00 +0000 2000",
      "Thu Feb 29 23:59:59 +0000 2024",
      "Sun Feb 28 00:00:00 +0000 2100",
    ]
    let fallbackAndInvalid = [
      // Invalid leap days.
      "Sun Feb 29 12:00:00 +0000 2026",
      "Mon Feb 29 12:00:00 +0000 2100",
      // Timezone offsets (must fall back to DateFormatter).
      "Mon Oct 05 20:00:00 +0800 2026",
      "Mon Oct 05 07:00:00 -0500 2026",
      "Mon Oct 05 17:30:00 +0530 2026",
      "Mon Oct 05 12:00:00 -0000 2026",
      "Mon Oct 05 12:00:00 +9999 2026",
      // Historical dates (< 1970) and alternate shapes (must fall back to DateFormatter).
      "Wed Dec 31 23:59:59 +0000 1969",
      "Mon Jan 01 00:00:00 +0000 1900",
      "Fri Oct 15 12:00:00 +0000 1582",
      "Thu Oct 04 12:00:00 +0000 1582",
      "Mon Oct 5 12:00:00 +0000 2026",
      "mon oct 05 12:00:00 +0000 2026",
      " Mon Oct 05 12:00:00 +0000 2026",
      "Mon Oct 05 12:00:00 +0000 2026 ",
      // Wrong weekday, out-of-range fields and malformed inputs.
      "Tue Oct 05 12:00:00 +0000 2026",
      "Sun Feb 29 00:00:00 +0000 2024",
      "Mon Oct 00 12:00:00 +0000 2026",
      "Mon Oct 32 12:00:00 +0000 2026",
      "Thu Apr 31 12:00:00 +0000 2026",
      "Mon Oct 05 24:00:00 +0000 2026",
      "Mon Oct 05 12:60:00 +0000 2026",
      "Mon Oct 05 12:00:60 +0000 2026",
      "2026-10-05T12:00:00Z",
      "[redacted]",
      "",
    ]

    var parser = NormalizationDateParser()
    for sample in canonicalValid {
      let expected = reference.date(from: sample)
      #expect(expected != nil, "Reference failed for \(sample)")
      #expect(parser.parse(sample) == expected, "First parse mismatch for \(sample)")
      #expect(parser.parse(sample) == expected, "Cached parse mismatch for \(sample)")
    }
    for sample in fallbackAndInvalid {
      let expected = reference.date(from: sample)
      #expect(parser.parse(sample) == expected, "First parse mismatch for \(sample)")
      #expect(parser.parse(sample) == expected, "Cached parse mismatch for \(sample)")
    }
    #expect(parser.parse("Thu Jan 01 00:00:00 +0000 1970") == Date(timeIntervalSince1970: 0))
    #expect(
      parser.parse("Mon Oct 05 12:00:00 +0000 2026") == Date(timeIntervalSince1970: 1_791_201_600))
    #expect(
      parser.parse("Mon Oct 05 20:00:00 +0800 2026") == Date(timeIntervalSince1970: 1_791_201_600))
    #expect(
      parser.parse("Fri Dec 31 23:59:59 +0000 9999")
        == Date(timeIntervalSince1970: 253_402_300_799))
    // DateFormatter may accept an inconsistent weekday. Preserve that behavior.
    let inconsistent = "Tue Oct 05 12:00:00 +0000 2026"
    #expect(parser.parse(inconsistent) == reference.date(from: inconsistent))
    #expect(parser.parse("Sun Feb 29 12:00:00 +0000 2026") == nil)
    #expect(parser.parse("Mon Feb 29 12:00:00 +0000 2100") == nil)
  }

  @Test func dateFieldPreservesPriorityConflictOrderNullMissingAndMillisecondBounds() throws {
    var state = try makeState()

    let userInvalidMS: JSONValue = .object([
      "__typename": .string("User"), "rest_id": .string("SYNTHETIC-u1"),
      "core": .object([
        "created_at_ms": .integer(-1),
        "created_at": .string("Mon Oct 05 12:00:00 +0000 2026"),
      ]),
      "privacy": .object(["protected": .bool(true)]),
      "legacy": .object(["protected": .bool(false)]),
    ])
    #expect(state.user(userInvalidMS) == UserIdentity(userID: "SYNTHETIC-u1"))
    #expect(state.entities.users.last?.joinedAt == .missing)
    #expect(state.entities.users.last?.protected == .value(true))
    #expect(
      state.issues == [
        DecodeIssue(path: ["core", "created_at_ms"], reason: .aliasConflict),
        DecodeIssue(path: ["core", "created_at"], reason: .invalidItem),
        DecodeIssue(path: ["privacy", "protected"], reason: .aliasConflict),
      ])

    let userNullDate: JSONValue = .object([
      "__typename": .string("User"), "rest_id": .string("SYNTHETIC-u2"),
      "core": .object(["created_at_ms": .null]),
      "legacy": .object(["created_at": .string("Mon Oct 05 12:00:00 +0000 2026")]),
    ])
    let issuesBeforeNull = state.issues.count
    #expect(state.user(userNullDate) == UserIdentity(userID: "SYNTHETIC-u2"))
    #expect(state.entities.users.last?.joinedAt == .null)
    #expect(
      Array(state.issues.dropFirst(issuesBeforeNull)) == [
        DecodeIssue(path: ["core", "created_at_ms"], reason: .aliasConflict)
      ])

    let postNegativeMS: JSONValue = .object([
      "__typename": .string("Tweet"), "rest_id": .string("SYNTHETIC-p1"),
      "details": .object([
        "full_text": .string("SYNTHETIC body"),
        "created_at_ms": .integer(-1000),
      ]),
    ])
    let issuesBeforePostMS = state.issues.count
    #expect(try state.post(postNegativeMS) == .present(PostIdentity(postID: "SYNTHETIC-p1")))
    #expect(state.entities.posts.last?.createdAt == .value(Date(timeIntervalSince1970: -1)))
    #expect(state.issues.count == issuesBeforePostMS)

    let postBadDate: JSONValue = .object([
      "__typename": .string("Tweet"), "rest_id": .string("SYNTHETIC-p2"),
      "details": .object([
        "full_text": .string("SYNTHETIC body"),
        "created_at_ms": .bool(false),
      ]),
      "legacy": .object(["created_at": .string("Mon Oct 05 12:00:00 +0000 2026")]),
    ])
    let issuesBeforeBadPost = state.issues.count
    #expect(try state.post(postBadDate) == .present(PostIdentity(postID: "SYNTHETIC-p2")))
    #expect(state.entities.posts.last?.createdAt == .missing)
    #expect(
      Array(state.issues.dropFirst(issuesBeforeBadPost)) == [
        DecodeIssue(path: ["details", "created_at_ms"], reason: .aliasConflict),
        DecodeIssue(path: ["details", "created_at_ms"], reason: .invalidItem),
      ])
  }

  @Test func fullBatchPreservesDuplicatePatchesPrivateDiagnosticsAndMixedDateShapes() async throws {
    let repeatedAuthor: JSONValue = .object([
      "result": .object([
        "__typename": .string("User"), "rest_id": .string("SYNTHETIC-repeat"),
        "core": .object([
          "name": .string("Modern Name"), "screen_name": .string("repeat_handle"),
          "created_at": .string("Mon Oct 05 12:00:00 +0000 2026"),
        ]),
        "privacy": .object(["protected": .bool(true)]),
        "relationship_perspectives": .object(["following": .bool(true), "muting": .bool(false)]),
        "legacy": .object([
          "name": .string("Legacy Name"), "protected": .bool(false),
          "following": .bool(false), "muting": .bool(false),
        ]),
      ])
    ])
    let quoteAuthor: JSONValue = .object([
      "result": .object([
        "__typename": .string("User"), "rest_id": .string("SYNTHETIC-quoted-author"),
        "core": .object([
          "name": .string("Quoted"), "screen_name": .string("quoted_handle"),
          "created_at": .string("Thu Feb 29 23:59:59 +0000 2024"),
        ]),
      ])
    ])
    let thirdAuthor: JSONValue = .object([
      "result": .object([
        "__typename": .string("User"), "rest_id": .string("SYNTHETIC-offset-author"),
        "core": .object([
          "name": .string("Offset"), "screen_name": .string("offset_handle"),
          "created_at": .string("Tue Oct 32 12:00:00 +0000 2026"),
        ]),
      ])
    ])
    let quotedPost: JSONValue = .object([
      "result": .object([
        "__typename": .string("Tweet"), "rest_id": .string("SYNTHETIC-q1"),
        "core": .object(["user_results": quoteAuthor]),
        "details": .object([
          "full_text": .string("Quoted text"),
          "created_at_ms": .integer(1_791_201_660_000),
        ]),
      ])
    ])
    let postOne: JSONValue = .object([
      "__typename": .string("Tweet"), "rest_id": .string("SYNTHETIC-p1"),
      "core": .object(["user_results": repeatedAuthor]),
      "legacy": .object([
        "full_text": .string("First post"),
        "created_at": .string("Mon Oct 05 12:05:00 +0000 2026"),
      ]),
      "quoted_status_result": quotedPost,
    ])
    let postTwo: JSONValue = .object([
      "__typename": .string("Tweet"), "rest_id": .string("SYNTHETIC-p2"),
      "core": .object(["user_results": repeatedAuthor]),
      "legacy": .object([
        "full_text": .string("Second post"),
        "created_at": .string("Mon Oct 05 20:10:00 +0800 2026"),
      ]),
    ])
    let postThree: JSONValue = .object([
      "__typename": .string("Tweet"), "rest_id": .string("SYNTHETIC-p3"),
      "core": .object(["user_results": thirdAuthor]),
      "legacy": .object(["full_text": .string("Third post")]),
      "created_at": .null,
    ])
    let entries: [JSONValue] = [postOne, postTwo, postThree].enumerated().map { index, tweet in
      .object([
        "entryId": .string("SYNTHETIC-e\(index + 1)"),
        "sortIndex": .string(String(30 - index)),
        "content": .object([
          "entryType": .string("TimelineTimelineItem"),
          "itemContent": .object([
            "itemType": .string("TimelineTweet"),
            "tweet_results": .object(["result": tweet]),
          ]),
        ]),
      ])
    }
    let response: JSONValue = .object([
      "timeline": .object([
        "instructions": .array([
          .object(["type": .string("TimelineAddEntries"), "entries": .array(entries)])
        ])
      ])
    ])

    let batch = try await TimelineNormalizer.normalize(
      response,
      profile: NormalizationProfile(
        name: "SYNTHETIC-batch", version: 1, timelinePath: ["timeline"], indexUnit: .unicodeScalar),
      context: NormalizationContext(
        query: QueryIdentity(account: AccountID(userID: "SYNTHETIC-viewer"), timeline: .home),
        direction: .refresh, responseRevision: "SYNTHETIC-rev"))

    // Duplicate UserPatch and RelationshipPatch occurrences for the repeated author must remain.
    let repeatedUsers = batch.entities.users.filter {
      $0.id == UserIdentity(userID: "SYNTHETIC-repeat")
    }
    #expect(repeatedUsers.count == 2)
    #expect(
      repeatedUsers.allSatisfy {
        $0.joinedAt == .value(Date(timeIntervalSince1970: 1_791_201_600))
          && $0.protected == .value(true) && $0.name == .value("Modern Name")
      })
    let repeatedRelationships = batch.entities.relationships.filter {
      $0.user == UserIdentity(userID: "SYNTHETIC-repeat")
    }
    #expect(repeatedRelationships.count == 2)
    #expect(
      repeatedRelationships.allSatisfy {
        $0.fields[.following] == .value(true) && $0.fields[.muted] == .value(false)
      })

    let quotedUser = try #require(
      batch.entities.users.first { $0.id == UserIdentity(userID: "SYNTHETIC-quoted-author") })
    #expect(
      quotedUser.joinedAt
        == .value(
          try #require(referenceDateFormatter().date(from: "Thu Feb 29 23:59:59 +0000 2024"))))

    let offsetUser = try #require(
      batch.entities.users.first { $0.id == UserIdentity(userID: "SYNTHETIC-offset-author") })
    #expect(offsetUser.joinedAt == .missing)

    let postsByID = Dictionary(
      uniqueKeysWithValues: batch.entities.posts.map { ($0.id.postID, $0) })
    #expect(
      postsByID["SYNTHETIC-q1"]?.createdAt == .value(Date(timeIntervalSince1970: 1_791_201_660)))
    #expect(
      postsByID["SYNTHETIC-p1"]?.createdAt == .value(Date(timeIntervalSince1970: 1_791_201_900)))
    #expect(
      postsByID["SYNTHETIC-p2"]?.createdAt == .value(Date(timeIntervalSince1970: 1_791_202_200)))
    #expect(postsByID["SYNTHETIC-p3"]?.createdAt == .null)

    let repeatedAuthorIssues: [DecodeIssue] = [
      DecodeIssue(path: ["core", "name"], reason: .aliasConflict),
      DecodeIssue(path: ["privacy", "protected"], reason: .aliasConflict),
      DecodeIssue(path: ["relationship_perspectives", "following"], reason: .aliasConflict),
    ]
    #expect(
      batch.issues
        == repeatedAuthorIssues + repeatedAuthorIssues + [
          DecodeIssue(path: ["core", "created_at"], reason: .invalidItem)
        ])
  }

  private func makeState() throws -> NormalizationState {
    NormalizationState(
      profile: try NormalizationProfile(
        name: "SYNTHETIC-unit", version: 1, timelinePath: ["timeline"], indexUnit: .unicodeScalar),
      context: NormalizationContext(
        query: QueryIdentity(account: AccountID(userID: "SYNTHETIC-viewer"), timeline: .home),
        direction: .refresh, responseRevision: "SYNTHETIC-rev"))
  }

  private func referenceDateFormatter() -> DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "EEE MMM dd HH:mm:ss Z yyyy"
    return formatter
  }

  private func referencePick(
    _ value: JSONValue, _ paths: [[String]], diagnoseConflict: Bool = true
  ) -> (value: JSONValue?, conflictPath: [String]?) {
    let found = paths.compactMap { path -> ([String], JSONValue)? in
      value.at(path).map { (path, $0) }
    }
    guard let first = found.first else { return (nil, nil) }
    let conflict =
      diagnoseConflict && found.dropFirst().contains(where: { $0.1 != first.1 })
      ? first.0 : nil
    return (first.1, conflict)
  }
}
