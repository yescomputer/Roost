import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct TopicTimelineTests {
  private let account = AccountID(userID: "synthetic-owner")
  private func fixture(_ name: String, contract: String) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/" + contract))
    let value = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(value.at(["contractID"]) == .string(contract))
    return try #require(value.at(["payload", "data"]))
  }
  private func directory(_ name: String) async throws -> NormalizedBatch {
    try await TimelineResponseShape.pinnableTimelines.normalize(
      fixture(name, contract: "RWEB-021"),
      profile: NormalizationProfile(
        name: "RWEB-021.web.1", version: 1, timelinePath: ["pinnable_timelines"],
        indexUnit: .unicodeScalar),
      context: NormalizationContext(
        query: QueryIdentity(account: account, timeline: .pinnable), direction: .refresh,
        responseRevision: name))
  }
  @Test(arguments: ["topic-directory-web", "topic-directory-native"])
  func officialDirectoryPreservesAllDistinctTagsAndCacheRoundTrip(_ name: String) async throws {
    let batch = try await directory(name)
    #expect(batch.issues.isEmpty, "\(batch.issues)")
    guard case .add(let entries) = batch.patch.instructions.last else {
      Issue.record("No directory")
      return
    }
    #expect(entries.count == 73)
    #expect(Set(entries.map(\.id)).count == 73)
    let saved = try JSONEncoder().encode(entries)
    #expect(try JSONDecoder().decode([TimelineEntry].self, from: saved) == entries)
    for entry in entries {
      guard case .item(.topic(let item)) = entry.content else {
        Issue.record("Not a tag")
        continue
      }
      #expect(item.id.hasPrefix("synthetic-"))
      #expect(entry.id.entryID == "topic-" + item.id)
    }
  }
  @Test func partialDirectoriesCarryIssuesSoTheyCannotAuthorizeEdits() async throws {
    #expect(try await !directory("topic-directory-duplicate").issues.isEmpty)
    #expect(try await !directory("topic-directory-unknown").issues.isEmpty)
  }
  @Test func officialDirectoryIncludesSparseListsCommunitiesAndAlreadyPinnedItems() async throws {
    let name = "pin-directory-lists-communities-web"
    let payload = try fixture(name, contract: "RWEB-021")
    let raw = try #require(payload.at(["pinnable_timelines", "pinnable_timelines"])?.arrayValue)
    let batch = try await directory(name)
    #expect(batch.issues.isEmpty, "\(batch.issues)")
    guard case .add(let entries) = batch.patch.instructions.last else {
      Issue.record("No directory")
      return
    }
    try #require(entries.count == 76)
    #expect(Set(entries.map(\.id)).count == 76)
    let list = try #require(raw.first?.at(["list"]))
    let community = try #require(raw[1].at(["community_results", "result"]))
    guard case .item(.list(let parsedList)) = entries[0].content,
      case .item(.community(let parsedCommunity)) = entries[1].content
    else {
      Issue.record("List and community must come first")
      return
    }
    #expect(parsedList.id == list.at(["rest_id"])?.stringValue)
    #expect(parsedList.id != list.at(["id"])?.stringValue)
    #expect(parsedList.following == nil && parsedList.ownerID == nil)
    #expect(parsedList.isPrivate == true)
    #expect(parsedCommunity.id == community.at(["rest_id"])?.stringValue)
    #expect(parsedCommunity.id != community.at(["id"])?.stringValue)
    #expect(parsedCommunity.role == nil && parsedCommunity.memberCount == nil)
    let expected =
      ["list-" + parsedList.id, "community-" + parsedCommunity.id]
      + raw.dropFirst(2).compactMap { $0.at(["tag"])?.stringValue.map { "topic-" + $0 } }
    #expect(entries.map(\.id.entryID) == expected)
    #expect(entries.map(\.sortIndex) == (0..<76).map(String.init))
    let pinned = try #require(payload.at(["pinned_timelines", "pinned_timelines"])?.arrayValue)
    #expect(pinned.count == 1)
    #expect(
      pinned.first?.at(["community_results", "result", "rest_id"])
        == community.at(["rest_id"]))
    let saved = try JSONEncoder().encode(entries)
    #expect(try JSONDecoder().decode([TimelineEntry].self, from: saved) == entries)
  }

  @Test func sparseDirectoryListUsesRestIDWithoutFollowOrOwnerFields() async throws {
    let list = directoryList(restID: "opaque-list-0007")
    let batch = try await normalizeDirectory([list])
    #expect(batch.issues.isEmpty)
    guard case .add(let entries) = batch.patch.instructions.last,
      case .item(.list(let item)) = entries.first?.content
    else {
      Issue.record("Sparse list was dropped")
      return
    }
    #expect(item.id == "opaque-list-0007")
    #expect(item.following == nil && item.ownerID == nil && item.ownerUsername == nil)
  }

  @Test func directoryRejectsUnknownTypesDuplicatesAndBase64OnlyListIDs() async throws {
    let list = directoryList(restID: "opaque-list-0007")
    let unknown: JSONValue = .object(["__typename": .string("GenericPinnedTimeline")])
    let cases: [([JSONValue], DecodeIssue.Reason, Int)] = [
      ([list, unknown], .unknownType, 1),
      ([list, list], .aliasConflict, 1),
      ([directoryList(restID: nil)], .missingIdentity, 0),
    ]
    for (items, reason, count) in cases {
      let batch = try await normalizeDirectory(items)
      #expect(batch.issues.contains { $0.reason == reason })
      guard case .add(let entries) = batch.patch.instructions.last else {
        Issue.record("No directory")
        continue
      }
      #expect(entries.count == count)
    }
  }

  private func directoryList(restID: String?) -> JSONValue {
    var fields: [String: JSONValue] = [
      "id": .string("TGlzdDpvbmx5LW9wYXF1ZQ=="), "mode": .string("Private"),
      "name": .string("Synthetic list"), "default_banner_media": .object([:]),
    ]
    fields["rest_id"] = restID.map(JSONValue.string)
    return .object(["__typename": .string("ListPinnedTimeline"), "list": .object(fields)])
  }

  private func normalizeDirectory(_ items: [JSONValue]) async throws -> NormalizedBatch {
    let raw: JSONValue = .object([
      "pinnable_timelines": .object([
        "pinnable_timelines": .array(items)
      ])
    ])
    return try await TimelineResponseShape.pinnableTimelines.normalize(
      raw,
      profile: NormalizationProfile(
        name: "test", version: 1, timelinePath: ["pinnable_timelines"], indexUnit: .unicodeScalar),
      context: NormalizationContext(
        query: QueryIdentity(account: account, timeline: .pinnable), direction: .refresh,
        responseRevision: "test"))
  }

  @Test func tagIdentityDoesNotCollideWithListAndTabLabelIsOnlyPresentation() throws {
    let raw: JSONValue = .object([
      "pinned_timelines": .object([
        "pinned_timelines": .array([
          .object([
            "__typename": .string("TagPinnedTimeline"), "tag": .string("0007"),
            "name": .string("Full topic"), "tab_label": .string("Short"),
          ]),
          .object([
            "__typename": .string("ListPinnedTimeline"),
            "list": .object(["id_str": .string("0007"), "name": .string("A list")]),
          ]),
        ])
      ])
    ])
    let batch = try PinnedTimelineNormalizer.normalize(
      raw,
      profile: NormalizationProfile(
        name: "test", version: 1, timelinePath: ["pinned_timelines"], indexUnit: .unicodeScalar),
      context: NormalizationContext(
        query: QueryIdentity(account: account, timeline: .pinned), direction: .refresh,
        responseRevision: "test"))
    #expect(batch.issues.isEmpty, "\(batch.issues)")
    guard case .add(let entries) = batch.patch.instructions.last else {
      Issue.record("No entries")
      return
    }
    #expect(entries.map(\.id.entryID) == ["topic-0007", "list-0007"])
    #expect(
      entries.first?.content
        == .item(.topic(TopicTimelineSummary(id: "0007", name: "Full topic", tabLabel: "Short"))))
  }
  @Test(arguments: ["topic-home-web", "topic-home-native", "topic-home-empty"])
  func topicHomeUsesTheExistingPostNormalizer(_ name: String) async throws {
    let batch = try await normalizeHome(name)
    if name != "topic-home-empty" {
      #expect(!batch.entities.posts.isEmpty)
      // Conservative capture redaction replaces URL, date/count strings and rich-text enum
      // values. These expected field diagnostics do not represent a live decoder failure.
      let expected: [DecodeIssue] = [
        DecodeIssue(path: ["avatar", "image_url"], reason: .invalidItem),
        DecodeIssue(path: ["banner", "image_url"], reason: .invalidItem),
        DecodeIssue(path: ["website", "url"], reason: .invalidItem),
        DecodeIssue(path: ["core", "created_at"], reason: .invalidItem),
        DecodeIssue(path: ["card", "url"], reason: .invalidItem),
        DecodeIssue(path: ["details", "created_at_ms"], reason: .invalidItem),
        DecodeIssue(path: ["views", "count"], reason: .invalidItem),
        DecodeIssue(path: ["richtext", "richtext_types"], reason: .unknownType),
      ]
      #expect(
        batch.issues.allSatisfy {
          expected.contains($0)
        },
        "Unexpected: \(batch.issues.filter { !expected.contains($0) })"
      )
    } else {
      #expect(batch.issues.isEmpty)
    }
  }
  @Test func malformedHomeIsNotAnEmptySuccess() async {
    await #expect(throws: (any Error).self) { try await normalizeHome("topic-home-malformed") }
  }
  private func normalizeHome(_ name: String) async throws -> NormalizedBatch {
    try await TimelineResponseShape.urt.normalize(
      fixture(name, contract: "XGQL-351"),
      profile: NormalizationProfile(
        name: "XGQL-351.web.3", version: 3, timelinePath: ["home", "home_timeline_urt"],
        indexUnit: .unicodeScalar),
      context: NormalizationContext(
        query: QueryIdentity(account: account, timeline: .topic, owner: "synthetic-ai"),
        direction: .refresh, responseRevision: name))
  }
}
