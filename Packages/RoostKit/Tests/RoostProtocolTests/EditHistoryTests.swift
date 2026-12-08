import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct EditHistoryTests {
  private let profile: NormalizationProfile

  init() throws {
    profile = try NormalizationProfile(
      name: "history", version: 1,
      timelinePath: ["tweet_result_by_rest_id", "result", "edit_history_timeline", "timeline"],
      indexUnit: .unicodeScalar)
  }

  private let timelinePath = [
    "tweet_result_by_rest_id", "result", "edit_history_timeline", "timeline",
  ]
  private var entriesPath: [String] { timelinePath + ["instructions", "1", "entries"] }
  private var latestPath: [String] {
    entriesPath + ["0", "content", "items", "0", "item", "itemContent", "tweet_results", "result"]
  }
  private var olderPath: [String] {
    entriesPath + ["1", "content", "items", "0", "item", "itemContent", "tweet_results", "result"]
  }
  private func fixture() throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(
        forResource: "history-two-versions-web", withExtension: "json",
        subdirectory: "Fixtures/RWEB-043"))
    let value = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    return try #require(value.at(["payload", "data"]))
  }
  private func context(
    _ response: JSONValue, owner: String? = nil, direction: LoadDirection = .refresh
  ) throws -> NormalizationContext {
    // JSONValue paths address objects only; the test helper also traverses captured arrays.
    let target = try #require(at(response, latestPath + ["rest_id"])?.stringValue)
    return NormalizationContext(
      query: QueryIdentity(
        account: AccountID(userID: "viewer"), timeline: .editHistory, owner: owner ?? target),
      direction: direction, responseRevision: "fixture")
  }
  @Test func observedHistoryRetainsIndependentPostsAndReadOnlyOldVersionWithoutPagination()
    async throws
  {
    let response = try fixture()
    #expect(at(response, olderPath + ["tweet", "__typename"]) == nil)
    let batch = try await TimelineResponseShape.editHistory.normalize(
      response, profile: profile, context: context(response))
    #expect(batch.entities.posts.count == 2)
    #expect(Set(batch.entities.posts.map(\.id)).count == 2)
    #expect(
      batch.entities.posts.allSatisfy {
        if case .value(let history)? = $0.editHistory { return history.versions.count == 2 }
        return false
      })
    #expect(
      batch.entities.postViewers.filter { $0.visibility == .value(.historicalVersion) }.count == 1)
    #expect(batch.patch.cursors.isEmpty)
    #expect(batch.patch.instructions.first == .clear)
    #expect(batch.patch.instructions.contains(.terminate(.append)))
    #expect(batch.patch.instructions.contains(.terminate(.prepend)))
    guard case .add(let entries) = batch.patch.instructions[1] else {
      Issue.record("Expected original modules")
      return
    }
    #expect(entries.count == 2)
    #expect(
      entries.allSatisfy {
        if case .module(let items) = $0.content { return items.count == 2 }
        return false
      })
  }
  /// The limited-action list and the termination instructions vary between responses; the
  /// versions are still read, and an old version still grants no interactions.
  @Test(arguments: ["restriction", "termination", "extra-instruction"])
  func historyToleratesVaryingRestrictionsAndInstructions(_ change: String) async throws {
    var response = try fixture()
    switch change {
    case "restriction":
      response = replacing(
        response, olderPath + ["limitedActionResults", "limited_actions", "0", "action"],
        .string("UnknownRestriction"))
    case "termination":
      response = replacing(
        response, timelinePath + ["instructions", "2", "direction"], .string("Bottom"))
    default:
      let instructions = try #require(
        at(response, timelinePath + ["instructions"])?.arrayValue)
      response = replacing(
        response, timelinePath + ["instructions"],
        .array(instructions + [.object(["type": .string("TimelineShowAlert")])]))
    }
    let batch = try await EditHistoryNormalizer.normalize(
      response, profile: profile, context: context(response))
    #expect(batch.entities.posts.count >= 2)
    #expect(batch.patch.instructions.first == .clear)
  }
  @Test(arguments: [
    "author", "lineage", "duplicate", "missing-version", "current-wrapper",
  ])
  func incompleteOrUnrelatedHistoryNeverClearsCachedVersions(_ failure: String) async throws {
    var response = try fixture()
    switch failure {
    case "author":
      response = replacing(
        response, olderPath + ["tweet", "core", "user_results", "result", "rest_id"],
        .string("another-author"))
    case "lineage":
      response = replacing(
        response, latestPath + ["edit_control", "edit_control_initial", "edit_tweet_ids"],
        .array([.string("unrelated"), try #require(at(response, latestPath + ["rest_id"]))]))
    case "duplicate":
      response = replacing(
        response, olderPath + ["tweet", "rest_id"],
        try #require(at(response, latestPath + ["rest_id"])))
    case "missing-version":
      response = replacing(response, entriesPath + ["1", "content", "items"], .array([]))
    default:
      response = replacing(response, latestPath + ["__typename"], .string("TweetUnavailable"))
    }
    await #expect(throws: (any Error).self) {
      try await EditHistoryNormalizer.normalize(
        response, profile: profile, context: context(response))
    }
  }
  @Test func ordinaryTimelineKeepsOldVisibilityRestrictedAndWrongTargetOrAppendIsRejected()
    async throws
  {
    let response = try fixture()
    let ordinary = try await TimelineNormalizer.normalize(
      response, profile: profile, context: context(response))
    #expect(
      ordinary.entities.postViewers.contains {
        if case .value(.limited) = $0.visibility { return true }
        return false
      })
    for ctx in [
      try context(response, owner: "another-current"), try context(response, direction: .append),
    ] {
      await #expect(throws: NormalizationError.unexpectedIdentity) {
        try await EditHistoryNormalizer.normalize(response, profile: profile, context: ctx)
      }
    }
  }
  @Test func editedMetadataIsAvailableBeforeOpeningHistoryAndRejectsInvalidCachedVersions() throws {
    let url = try #require(
      Bundle.module.url(
        forResource: "edited-metadata-web", withExtension: "json", subdirectory: "Fixtures/RWEB-043"
      ))
    let raw = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    let payload = try #require(raw.at(["payload"]))
    let batch = try SinglePostNormalizer.normalize(
      payload,
      profile: NormalizationProfile(
        name: "metadata", version: 1, timelinePath: [], indexUnit: .unicodeScalar),
      context: context(fixture()))
    guard case .value(let history)? = batch.entities.posts.first?.editHistory else {
      Issue.record("Expected edited metadata")
      return
    }
    #expect(history.versions.count == 2)
    #expect(history.versions.last == batch.entities.posts.first?.id)
    let invalid = JSONValue.object([
      "versions": .array([
        .object(["provider": .string("x"), "postID": .string("same")]),
        .object(["provider": .string("x"), "postID": .string("same")]),
      ])
    ])
    #expect(throws: DecodingError.self) {
      try JSONDecoder().decode(PostEditHistory.self, from: JSONEncoder().encode(invalid))
    }
  }
  @Test func unavailableHistoryDoesNotTurnIntoAnEmptySuccess() async throws {
    let url = try #require(
      Bundle.module.url(
        forResource: "history-unavailable-synthetic", withExtension: "json",
        subdirectory: "Fixtures/RWEB-043"))
    let raw = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    let payload = try #require(raw.at(["payload", "data"]))
    await #expect(throws: NormalizationError.missingTimeline) {
      try await EditHistoryNormalizer.normalize(
        payload, profile: profile, context: context(fixture()))
    }
  }

  @Test(arguments: [["[redacted]"], ["different"], ["current", "current"]])
  func invalidEditIdentitiesStayUnknown(_ identities: [String]) throws {
    let payload: JSONValue = .object([
      "__typename": .string("Tweet"), "rest_id": .string("current"),
      "edit_control": .object(["edit_tweet_ids": .array(identities.map(JSONValue.string))]),
    ])
    let batch = try SinglePostNormalizer.normalize(
      payload,
      profile: NormalizationProfile(
        name: "metadata", version: 1, timelinePath: [], indexUnit: .unicodeScalar),
      context: NormalizationContext(
        query: QueryIdentity(
          account: AccountID(userID: "reader"), timeline: .post, owner: "current"),
        direction: .refresh, responseRevision: "synthetic"))
    let diagnostic = DecodeIssue(path: ["edit_control", "edit_tweet_ids"], reason: .invalidItem)
    #expect(batch.issues.contains(diagnostic))
    #expect(batch.entities.posts.first?.editHistory == .missing)
  }

  private func at(_ value: JSONValue, _ path: [String]) -> JSONValue? {
    guard let key = path.first else { return value }
    if let array = value.arrayValue, let index = Int(key), array.indices.contains(index) {
      return at(array[index], Array(path.dropFirst()))
    }
    guard let child = value.objectValue?[key] else { return nil }
    return at(child, Array(path.dropFirst()))
  }
  private func replacing(_ value: JSONValue, _ path: [String], _ replacement: JSONValue)
    -> JSONValue
  {
    guard let key = path.first else { return replacement }
    if var array = value.arrayValue, let index = Int(key), array.indices.contains(index) {
      array[index] = replacing(array[index], Array(path.dropFirst()), replacement)
      return .array(array)
    }
    guard var object = value.objectValue, let child = object[key] else { return value }
    object[key] = replacing(child, Array(path.dropFirst()), replacement)
    return .object(object)
  }
}
