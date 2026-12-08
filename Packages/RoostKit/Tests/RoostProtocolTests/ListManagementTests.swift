import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct ListManagementTests {
  private let account = AccountID(userID: "synthetic-owner")
  @Test(arguments: ["delete-web", "delete-not-done-synthetic", "delete-missing-ack-synthetic"])
  func deletionAcknowledgementRequiresObservedDone(_ name: String) throws {
    #expect(
      ListManagementProtocol.isDeletionAcknowledged(try fixture("RWEB-032", name))
        == (name == "delete-web"))
  }
  @Test(
    arguments: ["RWEB-027", "RWEB-029", "RWEB-030", "RWEB-031"],
    ["list-web", "list-missing-id-synthetic", "list-unknown-privacy-synthetic"])
  func writeShapesRequireStableIdentityAndKnownPrivacy(_ contract: String, _ name: String) throws {
    let data = try fixture(contract, name)
    if name == "list-web" {
      let id = try #require(data.at(["list", "id_str"])?.stringValue)
      let ownerID = try #require(
        data.at(["list", "user_results", "result", "rest_id"])?.stringValue)
      let list = try ListManagementProtocol.list(
        data, path: ["list"], owner: account, requestedID: id)
      #expect(list.id == id && list.ownerID == ownerID)
      #expect(list.name == "[redacted]" && list.description == "[redacted]")
      #expect(list.isPrivate == (contract == "RWEB-027"))
    } else {
      #expect(throws: NormalizationError.unexpectedIdentity) {
        try ListManagementProtocol.list(data, path: ["list"], owner: account)
      }
    }
  }

  @Test(arguments: [
    "members-empty-web", "members-one-web", "members-unavailable-synthetic",
    "members-wrong-subject-synthetic",
  ])
  func memberDirectoryEmptyUnavailableAndWrongSubjectRemainDistinct(_ name: String) async throws {
    let profile = try NormalizationProfile(
      name: "list-members", version: 1, timelinePath: ["list", "members_timeline", "timeline"],
      indexUnit: .unicodeScalar)
    let query = QueryIdentity(account: account, timeline: .listMembers, owner: "synthetic-list")
    let context = NormalizationContext(query: query, direction: .refresh, responseRevision: "test")
    let data = try fixture("RWEB-028", name)
    switch name {
    case "members-empty-web", "members-one-web":
      let batch = try await ListMembersNormalizer.normalize(
        data, profile: profile, context: context)
      #expect(onlyRedactedProfilePresentationFields(batch.issues))
      #expect(batch.patch.instructions.first == .clear)
      #expect(batch.patch.instructions.contains(.terminate(.append)))
      #expect(batch.patch.instructions.contains(.terminate(.prepend)))
      #expect(batch.entities.posts.isEmpty)
      #expect(batch.entities.users.count == (name == "members-one-web" ? 1 : 0))
      #expect(batch.entities.users.allSatisfy { $0.id.userID.hasPrefix("synthetic-") })
      for value in batch.patch.cursors.values {
        if case .value(let cursor) = value {
          #expect(cursor.context == ListMembersNormalizer.cursorContext(list: "synthetic-list"))
        }
      }
    case "members-unavailable-synthetic":
      await #expect(throws: NormalizationError.missingTimeline) {
        try await ListMembersNormalizer.normalize(data, profile: profile, context: context)
      }
    default:
      await #expect(throws: NormalizationError.unexpectedIdentity) {
        try await ListMembersNormalizer.normalize(data, profile: profile, context: context)
      }
    }
  }

  @Test func observedMemberPagesKeepTwentyThenSixAndAppendWithoutClearing() async throws {
    let profile = try NormalizationProfile(
      name: "list-members", version: 1,
      timelinePath: ["list", "members_timeline", "timeline"], indexUnit: .unicodeScalar)
    let query = QueryIdentity(account: account, timeline: .listMembers, owner: "synthetic-list")
    let first = try await ListMembersNormalizer.normalize(
      fixture("RWEB-028", "members-page-1-web"), profile: profile,
      context: NormalizationContext(query: query, direction: .refresh, responseRevision: "first"))
    let next = try await ListMembersNormalizer.normalize(
      fixture("RWEB-028", "members-page-2-web"), profile: profile,
      context: NormalizationContext(query: query, direction: .append, responseRevision: "next"))
    #expect(onlyRedactedProfilePresentationFields(first.issues))
    #expect(onlyRedactedProfilePresentationFields(next.issues))
    #expect(first.entities.users.count == 20 && next.entities.users.count == 6)
    #expect(
      Set(first.entities.users.map(\.id)).isDisjoint(with: Set(next.entities.users.map(\.id))))
    #expect(first.patch.instructions.contains(.clear) && !next.patch.instructions.contains(.clear))
    #expect(!first.patch.instructions.contains(.terminate(.append)))
    #expect(next.patch.instructions.contains(.terminate(.append)))
  }

  @Test func memberSubjectCannotBeAProfileDirectoryAndWriteCannotAdoptAnotherList() async throws {
    let data = try fixture("RWEB-027", "list-web")
    #expect(throws: NormalizationError.unexpectedIdentity) {
      try ListManagementProtocol.list(data, path: ["list"], owner: account, requestedID: "another")
    }
    let profile = try NormalizationProfile(
      name: "members", version: 1, timelinePath: ["list"], indexUnit: .unicodeScalar)
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await ListMembersNormalizer.normalize(
        data, profile: profile,
        context: NormalizationContext(
          query: QueryIdentity(
            account: account, timeline: .userDirectory, owner: "synthetic-list",
            child: "following"), direction: .refresh, responseRevision: "test"))
    }
  }

  /// Capture redaction deliberately invalidates URLs and dates; these presentation fields
  /// cannot be used to claim a raw envelope was clean. Member identity and paging stay exact.
  private func onlyRedactedProfilePresentationFields(_ issues: [DecodeIssue]) -> Bool {
    let paths: Set<[String]> = [
      ["avatar", "image_url"], ["banner", "image_url"], ["website", "url"],
      ["core", "created_at"],
    ]
    return issues.allSatisfy { $0.reason == .invalidItem && paths.contains($0.path) }
  }

  private func fixture(_ contract: String, _ name: String) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/" + contract))
    let value = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    return try #require(value.at(["payload", "data"]))
  }
}
