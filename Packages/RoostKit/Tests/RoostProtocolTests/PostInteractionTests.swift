import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct PostInteractionTests {
  private let account = AccountID(userID: "synthetic-viewer")
  private func fixture(_ name: String, quotes: Bool) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json",
        subdirectory: "Fixtures/" + (quotes ? "XGQL-398" : "RWEB-044")))
    return try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
  }
  private func normalize(
    _ fixture: JSONValue, quotes: Bool, direction: LoadDirection = .refresh,
    child: String? = nil
  ) async throws -> NormalizedBatch {
    let target = try #require(fixture.at(["observedRequest", "tweet_id"])?.stringValue)
    let profile = try NormalizationProfile(
      name: "post-directory", version: 1,
      timelinePath: quotes
        ? ["search_by_raw_query", "search_timeline", "timeline"]
        : ["retweeters_timeline", "timeline"], indexUnit: .unicodeScalar)
    return try await TimelineResponseShape.postInteractions.normalize(
      try #require(fixture.at(["payload", "data"])), profile: profile,
      context: NormalizationContext(
        query: QueryIdentity(
          account: account, timeline: .postInteractions, owner: target,
          child: child ?? (quotes ? "quotes" : "reposts")),
        direction: direction, responseRevision: "fixture"))
  }
  private func entries(_ batch: NormalizedBatch) -> [TimelineEntry] {
    batch.patch.instructions.flatMap {
      if case .add(let entries) = $0 { return entries }
      return []
    }
  }

  @Test func observedRepostsKeep25UsersAndOneUnavailableOccurrenceWithoutAppendingAClear()
    async throws
  {
    let firstFixture = try fixture("reposts-first-web", quotes: false)
    let nextFixture = try fixture("reposts-next-web", quotes: false)
    let first = try await normalize(firstFixture, quotes: false)
    let next = try await normalize(nextFixture, quotes: false, direction: .append)
    #expect(first.entities.users.count == 20 && next.entities.users.count == 5)
    #expect(first.entities.posts.isEmpty && next.entities.posts.isEmpty)
    let users = first.entities.users + next.entities.users
    #expect(Set(users.map(\.id)).count == 25)
    #expect(first.patch.instructions.first == .clear)
    #expect(!next.patch.instructions.contains(.clear))
    #expect(next.patch.instructions.contains(.terminate(.append)))
    let rows = (entries(first) + entries(next)).filter {
      if case .item(.cursor) = $0.content { return false }
      return true
    }
    #expect(rows.count == 26 && Set(rows.map(\.id)).count == 26)
    #expect(
      rows.filter {
        if case .item(.unknown) = $0.content { return true }
        return false
      }.count == 1)
    let firstCursor = try #require(first.patch.cursors[.bottom])
    let target = try #require(firstFixture.at(["observedRequest", "tweet_id"])?.stringValue)
    guard case .value(let cursor) = firstCursor else {
      Issue.record("Expected Bottom")
      return
    }
    #expect(nextFixture.at(["observedRequest", "cursor"]) == .string(cursor.token))
    #expect(
      cursor.context
        == PostInteractionNormalizer.cursorContext(
          account: account, post: target,
          directory: "reposts"))
  }

  @Test(arguments: ["quotes-empty-web", "quotes-counted-empty-web"])
  func actualEmptyQuoteResultsTerminateWithoutMakingTheFocalCountZero(_ name: String) async throws {
    let batch = try await normalize(fixture(name, quotes: true), quotes: true)
    #expect(batch.entities.posts.isEmpty)
    #expect(batch.patch.cursors.isEmpty)
    #expect(batch.patch.instructions.first == .clear)
    #expect(batch.patch.instructions.contains(.terminate(.append)))
  }
  @Test func observedEmptyRepostDirectoryIsAnExplicitEmptySnapshot() async throws {
    let batch = try await normalize(fixture("reposts-empty-web", quotes: false), quotes: false)
    #expect(batch.entities.users.isEmpty && batch.entities.posts.isEmpty)
    #expect(batch.patch.instructions.first == .clear)
    #expect(batch.patch.instructions.contains(.terminate(.append)))
  }
  @Test func actualVisibleQuotesRemainTwoIndependentPostsLinkedToTheFocalPost() async throws {
    let value = try fixture("quotes-nonempty-web", quotes: true)
    let batch = try await normalize(value, quotes: true)
    let focal = try #require(value.at(["observedRequest", "tweet_id"])?.stringValue)
    let quotes = entries(batch).compactMap { row -> PostIdentity? in
      if case .item(.post(let reference, nil)) = row.content { return reference.identity }
      return nil
    }
    #expect(quotes.count == 2 && Set(quotes).count == 2)
    #expect(Set(batch.entities.posts.map(\.id)).count == 3)
    #expect(!quotes.contains(PostIdentity(postID: focal)))
    for id in quotes {
      #expect(
        batch.entities.posts.first { $0.id == id }?.quote
          == .value(.present(PostIdentity(postID: focal))))
    }
    #expect(batch.patch.cursors.isEmpty && batch.patch.instructions.contains(.terminate(.append)))
  }
  @Test func ownLikesActualUserAndSyntheticEmptyRemainDistinctFromMissingData() async throws {
    func load(_ name: String) throws -> JSONValue {
      let url = try #require(
        Bundle.module.url(
          forResource: name, withExtension: "json", subdirectory: "Fixtures/RWEB-045"))
      return try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    }
    func read(_ value: JSONValue) async throws -> NormalizedBatch {
      try await PostInteractionNormalizer.normalize(
        try #require(value.at(["payload", "data"])),
        profile: NormalizationProfile(
          name: "own-likes", version: 1, timelinePath: ["favoriters_timeline", "timeline"],
          indexUnit: .unicodeScalar),
        context: NormalizationContext(
          query: QueryIdentity(
            account: account, timeline: .postInteractions,
            owner: try #require(value.at(["observedRequest", "tweet_id"])?.stringValue),
            child: "likes"), direction: .refresh, responseRevision: "fixture"))
    }
    let value = try load("likes-nonempty-web")
    let batch = try await read(value)
    #expect(batch.entities.users.count == 1 && batch.entities.posts.isEmpty)
    #expect(
      batch.entities.users.first?.id.userID
        == value.at(["observedRequest", "user_id"])?.stringValue)
    #expect(batch.patch.cursors.isEmpty && batch.patch.instructions.contains(.terminate(.append)))
    let empty = try await read(load("likes-empty-synthetic"))
    #expect(empty.entities.users.isEmpty && empty.patch.instructions.first == .clear)
    await #expect(throws: NormalizationError.self) {
      try await read(load("likes-missing-root-synthetic"))
    }
  }
  @Test func syntheticVisibleQuoteIsIndependentAndCannotBecomeAForeignOrSelfQuote() async throws {
    let value = try fixture("quotes-nonempty-synthetic", quotes: true)
    let batch = try await normalize(value, quotes: true)
    #expect(batch.entities.posts.count == 2)
    guard case .item(.post(let reference, _)) = try #require(entries(batch).first).content else {
      Issue.record("Expected the quote occurrence")
      return
    }
    #expect(reference.identity?.postID == "synthetic-quote")
    #expect(
      batch.entities.posts.first { $0.id.postID == "synthetic-quote" }?.quote
        == .value(.present(PostIdentity(postID: "synthetic-focal"))))
    for target in ["foreign", "synthetic-quote"] {
      var root = try #require(value.objectValue)
      root["observedRequest"] = .object(["tweet_id": .string(target)])
      await #expect(throws: NormalizationError.unexpectedIdentity) {
        try await normalize(.object(root), quotes: true)
      }
    }
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await normalize(value, quotes: true, direction: .append)
    }
  }
  /// One result that does not belong in the directory is left out; the quotes stay.
  @Test func aStrayResultIsSkippedWithoutLosingThePage() async throws {
    let value = try fixture("quotes-nonempty-synthetic", quotes: true)
    let path = ["payload", "data", "search_by_raw_query", "search_timeline", "timeline"]
    let timeline = try #require(value.at(path)?.objectValue)
    var instructions = try #require(timeline["instructions"]?.arrayValue)
    var add = try #require(instructions[0].objectValue)
    let stray: JSONValue = .object([
      "entryId": .string("synthetic-user-entry"), "sortIndex": .string("0"),
      "content": .object([
        "entryType": .string("TimelineTimelineItem"),
        "itemContent": .object([
          "itemType": .string("TimelineUser"),
          "user_results": .object([
            "result": .object([
              "__typename": .string("User"), "rest_id": .string("synthetic-stray"),
              "legacy": .object(["name": .string("Stray"), "screen_name": .string("stray")]),
            ])
          ]),
        ]),
      ]),
    ])
    add["entries"] = .array(try #require(add["entries"]?.arrayValue) + [stray])
    instructions[0] = .object(add)
    var replaced = timeline
    replaced["instructions"] = .array(instructions)
    var root = try #require(value.objectValue)
    root["payload"] = .object([
      "data": .object([
        "search_by_raw_query": .object(["search_timeline": .object(["timeline": .object(replaced)])]
        )
      ])
    ])
    let batch = try await normalize(.object(root), quotes: true)
    let rows = entries(batch)
    #expect(rows.count == 1)
    guard case .item(.post(let reference, nil)) = try #require(rows.first).content else {
      Issue.record("Expected the quote")
      return
    }
    #expect(reference.identity?.postID == "synthetic-quote")
  }
  @Test func missingOrUnknownInstructionsAndCrossDirectoryContentNeverClearTheCache() async throws {
    let value = try fixture("quotes-nonempty-synthetic", quotes: true)
    let instructionSets: [[JSONValue]] = [[], [.object(["type": .string("FutureInstruction")])]]
    for instructions in instructionSets {
      var root = try #require(value.objectValue)
      root["payload"] = .object([
        "data": .object([
          "search_by_raw_query": .object([
            "search_timeline": .object([
              "timeline": .object([
                "instructions": .array(instructions)
              ])
            ])
          ])
        ])
      ])
      await #expect(throws: NormalizationError.malformedInstructions) {
        try await normalize(.object(root), quotes: true)
      }
    }
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await normalize(value, quotes: true, child: "likes")
    }
    var root = try #require(value.objectValue)
    root["payload"] = .object([
      "data": .object([
        "retweeters_timeline": try #require(
          value.at(["payload", "data", "search_by_raw_query", "search_timeline"]))
      ])
    ])
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await normalize(.object(root), quotes: false)
    }
  }
}
