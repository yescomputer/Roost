import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

/// A list read by ID (RWEB-012) as X's web client and Roost read it on 2026-09-28: the list
/// becomes its page's header, pinned above the posts.
struct ListHeaderTests {
  private static func fixture(_ name: String) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/RWEB-012")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["contractID"]) == .string("RWEB-012"))
    return try #require(fixture.at(["payload", "data"]))
  }

  private static let profile: NormalizationProfile = {
    do {
      return try NormalizationProfile(
        name: "RWEB-012.web.1", version: 1, timelinePath: ["list"], indexUnit: .unicodeScalar)
    } catch { preconditionFailure("invalid profile") }
  }()

  private static func context(owner: String?) -> NormalizationContext {
    NormalizationContext(
      query: QueryIdentity(account: AccountID(userID: "fixture"), timeline: .list, owner: owner),
      direction: .refresh, responseRevision: "fixture")
  }

  @Test(arguments: [
    "list-web-1", "list-web-2", "list-roost-1", "list-roost-2", "list-roost-3", "list-roost-4",
  ])
  func recordedListsBecomeTheirPagesHeader(_ name: String) async throws {
    let data = try Self.fixture(name)
    let id = try #require(data.at(["list", "id_str"])?.stringValue)
    let batch = try await TimelineResponseShape.listHeader.normalize(
      data, profile: Self.profile, context: Self.context(owner: id))
    #expect(batch.issues.isEmpty)
    guard batch.patch.instructions.count == 1, case .pin(let entry) = batch.patch.instructions[0],
      case .item(.list(let list)) = entry.content
    else {
      Issue.record("Not one pinned list")
      return
    }
    #expect(entry.id.entryID == ListHeaderNormalizer.headerEntryID)
    // The web shape: `mode` for privacy, `user_results` for the owner, a follower count.
    #expect(list.id == id && list.name == "[redacted]" && list.isPrivate == false)
    #expect(list.ownerUsername == "[redacted]")
    #expect(list.ownerID == data.at(["list", "user_results", "result", "rest_id"])?.stringValue)
    #expect(list.ownerID != nil)
    #expect(list.memberCount != nil && list.subscriberCount != nil)
    #expect(batch.patch.cursors.isEmpty)
  }

  @Test func listOwnershipSurvivesCachingAndOldCachesKeepItUnknown() throws {
    let list = ListSummary(id: "7", name: "Swift", following: false, ownerID: "opaque-owner")
    let data = try JSONEncoder().encode(list)
    #expect(try JSONDecoder().decode(ListSummary.self, from: data) == list)
    var old = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    old.removeValue(forKey: "ownerID")
    let restored = try JSONDecoder().decode(
      ListSummary.self, from: JSONSerialization.data(withJSONObject: old))
    #expect(restored.ownerID == nil && restored.following == false && restored.id == "7")
  }

  @Test func aListOtherThanThePagesIsRefused() async throws {
    let data = try Self.fixture("list-web-1")
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await TimelineResponseShape.listHeader.normalize(
        data, profile: Self.profile, context: Self.context(owner: "another-list"))
    }
  }

  @Test func theHeaderIsPinnedAfterThePostsOfTheSamePage() async throws {
    let data = try Self.fixture("list-roost-1")
    let id = try #require(data.at(["list", "id_str"])?.stringValue)
    let context = Self.context(owner: id)
    let header = try await TimelineResponseShape.listHeader.normalize(
      data, profile: Self.profile, context: context)
    let post = TimelineEntry(
      id: EntryIdentity(query: context.query, entryID: "post"), sortIndex: "1",
      content: .item(.label("post")))
    let posts = NormalizedBatch(
      entities: EntityDelta(),
      patch: TimelinePatch(
        query: context.query, direction: .refresh, instructions: [.add([post])],
        cursors: [.bottom: .value(TimelineCursor(token: "older"))]), issues: [])
    let combined = try ListHeaderNormalizer.combining(header, with: posts)
    #expect(combined.patch.instructions.count == 2)
    #expect(combined.patch.instructions.first == .add([post]))
    #expect(combined.patch.cursors[.bottom] == .value(TimelineCursor(token: "older")))
    let other = NormalizedBatch(
      entities: EntityDelta(),
      patch: TimelinePatch(
        query: Self.context(owner: "another-list").query, direction: .refresh, instructions: [],
        cursors: [:]), issues: [])
    #expect(throws: NormalizationError.unexpectedIdentity) {
      try ListHeaderNormalizer.combining(header, with: other)
    }
  }
}

/// A community read by ID (RWEB-015) as X's web client and Roost read it on 2026-09-29: the
/// community becomes its page's header, with its description, member count, the viewer's role,
/// join policy and rules.
struct CommunityHeaderTests {
  private static let profile: NormalizationProfile = {
    do {
      return try NormalizationProfile(
        name: "RWEB-015.web.1", version: 1, timelinePath: ["communityResults", "result"],
        indexUnit: .unicodeScalar)
    } catch { preconditionFailure("invalid profile") }
  }()

  @Test(arguments: [
    "community-web", "community-roost-1", "community-roost-2", "community-roost-3",
    "community-roost-4",
  ])
  func recordedCommunitiesBecomeTheirPagesHeader(_ name: String) async throws {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/RWEB-015")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["contractID"]) == .string("RWEB-015"))
    let data = try #require(fixture.at(["payload", "data"]))
    let id = try #require(data.at(["communityResults", "result", "id_str"])?.stringValue)
    for sort in ["latest", "top"] {
      let context = NormalizationContext(
        query: QueryIdentity(
          account: AccountID(userID: "fixture"), timeline: .community, owner: id, sort: sort),
        direction: .refresh, responseRevision: name)
      let batch = try await TimelineResponseShape.communityHeader.normalize(
        data, profile: Self.profile, context: context)
      #expect(batch.issues.isEmpty)
      guard batch.patch.instructions.count == 1, case .pin(let entry) = batch.patch.instructions[0],
        case .item(.community(let community)) = entry.content
      else {
        Issue.record("Not one pinned community")
        return
      }
      #expect(entry.id.entryID == CommunityHeaderNormalizer.headerEntryID)
      #expect(community.id == id && community.name == "[redacted]")
      #expect(community.description == "[redacted]" && community.memberCount != nil)
      #expect(community.role == "Member" && community.joinPolicy == "Open")
      #expect(community.rules?.count == 4)
    }
    let other = NormalizationContext(
      query: QueryIdentity(
        account: AccountID(userID: "fixture"), timeline: .community, owner: "x"),
      direction: .refresh, responseRevision: name)
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await TimelineResponseShape.communityHeader.normalize(
        data, profile: Self.profile, context: other)
    }
  }

  /// Before joining, the account's role is NonMember and the community is open to join.
  @Test func aCommunityNotYetJoinedReadsAsNonMember() async throws {
    let url = try #require(
      Bundle.module.url(
        forResource: "community-nonmember-web", withExtension: "json",
        subdirectory: "Fixtures/RWEB-015"))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    let data = try #require(fixture.at(["payload", "data"]))
    let id = try #require(data.at(["communityResults", "result", "id_str"])?.stringValue)
    let batch = try await TimelineResponseShape.communityHeader.normalize(
      data, profile: Self.profile,
      context: NormalizationContext(
        query: QueryIdentity(
          account: AccountID(userID: "fixture"), timeline: .community, owner: id),
        direction: .refresh, responseRevision: "fixture"))
    #expect(batch.issues.isEmpty)
    guard case .pin(let entry) = batch.patch.instructions.first,
      case .item(.community(let community)) = entry.content
    else {
      Issue.record("No header")
      return
    }
    #expect(community.role == "NonMember" && community.joinPolicy == "Open")
  }
}
