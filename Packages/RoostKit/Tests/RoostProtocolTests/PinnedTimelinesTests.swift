import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

/// The pinned set as X returned it on 2026-09-28 (RWEB-005): first with a community pinned,
/// one CommunityPinnedTimeline whose community carries `id_str`, a name and a member count;
/// then with a list pinned as well, a ListPinnedTimeline after it.
struct PinnedTimelinesTests {
  @Test(arguments: ["pinned-roost-1", "pinned-roost-2", "pinned-roost-3", "pinned-web"])
  func recordedPinnedSetsReadAsOneCommunity(_ name: String) throws {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/RWEB-005")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["contractID"]) == .string("RWEB-005"))
    let data = try #require(fixture.at(["payload"]))
    let query = QueryIdentity(account: AccountID(userID: "fixture-account"), timeline: .pinned)
    let batch = try PinnedTimelineNormalizer.normalize(
      data,
      profile: try NormalizationProfile(
        name: "RWEB-005.web.1", version: 1, timelinePath: ["pinned_timelines"],
        indexUnit: .unicodeScalar),
      context: NormalizationContext(query: query, direction: .refresh, responseRevision: name))
    #expect(batch.issues.isEmpty)
    guard case .add(let entries) = batch.patch.instructions.last else {
      Issue.record("No entries")
      return
    }
    #expect(entries.count == 1)
    guard case .item(.community(let community)) = entries.first?.content else {
      Issue.record("Not a community")
      return
    }
    #expect(community.id.hasPrefix("synthetic-") && community.name == "[redacted]")
    #expect(community.memberCount != nil)
    #expect(entries.first?.id.entryID == "community-" + community.id)
    #expect(batch.patch.instructions.first == .clear)
  }

  /// A community and a list, kept in X's order; each entry is named after its kind and ID.
  @Test(arguments: [
    "pinned-list-web", "pinned-list-roost-1", "pinned-list-roost-2", "pinned-list-roost-3",
  ])
  func recordedPinnedSetsReadACommunityAndAList(_ name: String) throws {
    let batch = try Self.normalize(name)
    #expect(batch.issues.isEmpty)
    guard case .add(let entries) = batch.patch.instructions.last else {
      Issue.record("No entries")
      return
    }
    #expect(entries.count == 2)
    var lists = 0
    var communities = 0
    for entry in entries {
      switch entry.content {
      case .item(.list(let list)):
        lists += 1
        #expect(list.id.hasPrefix("synthetic-") && list.name == "[redacted]")
        #expect(list.memberCount != nil)
        #expect(entry.id.entryID == "list-" + list.id)
      case .item(.community(let community)):
        communities += 1
        #expect(entry.id.entryID == "community-" + community.id)
      default: Issue.record("Neither a list nor a community")
      }
    }
    #expect(lists == 1 && communities == 1)
  }

  private static func normalize(_ name: String) throws -> NormalizedBatch {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/RWEB-005")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["contractID"]) == .string("RWEB-005"))
    let query = QueryIdentity(account: AccountID(userID: "fixture-account"), timeline: .pinned)
    return try PinnedTimelineNormalizer.normalize(
      try #require(fixture.at(["payload"])),
      profile: try NormalizationProfile(
        name: "RWEB-005.web.1", version: 1, timelinePath: ["pinned_timelines"],
        indexUnit: .unicodeScalar),
      context: NormalizationContext(query: query, direction: .refresh, responseRevision: name))
  }
}
