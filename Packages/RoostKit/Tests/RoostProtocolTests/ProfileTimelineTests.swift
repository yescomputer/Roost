import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct ProfileTimelineTests {
  private let profile: NormalizationProfile

  init() throws {
    profile = try NormalizationProfile(
      name: "profile-section", version: 1,
      timelinePath: ["user", "result", "timeline", "timeline"], indexUnit: .unicodeScalar)
  }

  @Test(
    arguments: ["RWEB-022", "RWEB-023", "RWEB-024", "RWEB-025", "RWEB-026"],
    [
      "profile-empty-web", "profile-nonempty-synthetic", "profile-unavailable-synthetic",
    ])
  func reviewedShapesKeepVisiblePeopleMediaAndUnavailableDistinct(
    _ contract: String, _ name: String
  )
    async throws
  {
    let data = try fixture(contract, name)
    let directory = ["RWEB-025", "RWEB-026"].contains(contract)
    let query = QueryIdentity(
      account: AccountID(userID: "viewer"), timeline: directory ? .userDirectory : .user,
      owner: "target",
      child: contract == "RWEB-025" ? "followers" : contract == "RWEB-026" ? "following" : nil)
    let context = NormalizationContext(
      query: query, direction: .refresh, responseRevision: "fixture")
    let shape: TimelineResponseShape = directory ? .userDirectory : .urt
    if name == "profile-unavailable-synthetic" {
      await #expect(throws: NormalizationError.missingTimeline) {
        try await shape.normalize(data, profile: profile, context: context)
      }
      return
    }
    let batch = try await shape.normalize(data, profile: profile, context: context)
    #expect(!batch.issues.contains { $0.reason == .unknownType || $0.reason == .missingIdentity })
    if name == "profile-empty-web" {
      #expect(batch.entities.users.isEmpty && batch.entities.posts.isEmpty)
    } else if directory {
      #expect(batch.patch.instructions.first == .clear)
      #expect(batch.entities.users.map(\.id.userID) == ["synthetic-person"])
      #expect(batch.entities.posts.isEmpty)
      #expect(
        batch.patch.cursors[.bottom]
          == .value(
            TimelineCursor(
              token: "synthetic-next",
              context: UserDirectoryNormalizer.cursorContext(
                user: "target", directory: query.child!))))
    } else {
      #expect(batch.entities.posts.count == 1)
      if ["RWEB-023", "RWEB-024"].contains(contract),
        case .value(let media) = batch.entities.posts.first?.media
      {
        #expect(media.first?.kind == (contract == "RWEB-023" ? .image : .video))
      }
    }
  }

  @Test func directoryCannotAdoptAnotherSubjectOrUnsupportedKind() async throws {
    let query = QueryIdentity(
      account: AccountID(userID: "viewer"), timeline: .userDirectory, owner: "target",
      child: "following")
    let mismatch: JSONValue = .object([
      "user": .object(["result": .object(["rest_id": .string("another")])])
    ])
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await UserDirectoryNormalizer.normalize(
        mismatch, profile: profile,
        context: NormalizationContext(
          query: query, direction: .refresh, responseRevision: "fixture"))
    }
    let unsupported = QueryIdentity(
      account: query.account, timeline: .userDirectory, owner: "target", child: "paid")
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await UserDirectoryNormalizer.normalize(
        mismatch, profile: profile,
        context: NormalizationContext(
          query: unsupported, direction: .refresh, responseRevision: "fixture"))
    }
  }
  @Test(arguments: ["RWEB-025", "RWEB-026"])
  func capturedPublicDirectoriesKeepAllVisibleUsersAndBothTerminalDirections(_ contract: String)
    async throws
  {
    let query = QueryIdentity(
      account: AccountID(userID: "viewer"), timeline: .userDirectory, owner: "opaque-subject",
      child: contract == "RWEB-025" ? "followers" : "following")
    let batch = try await UserDirectoryNormalizer.normalize(
      fixture(contract, "profile-public-web"), profile: profile,
      context: NormalizationContext(query: query, direction: .refresh, responseRevision: "fixture"))
    #expect(batch.entities.users.count == 50)
    #expect(batch.entities.posts.isEmpty)
    #expect(batch.patch.instructions.contains(.terminate(.append)))
    #expect(batch.patch.instructions.contains(.terminate(.prepend)))
    #expect(!batch.issues.contains { $0.reason == .unknownType || $0.reason == .missingIdentity })
  }

  private func fixture(_ contract: String, _ name: String) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/" + contract))
    let value = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    return try #require(value.at(["payload", "data"]))
  }

  @Test(
    arguments: ["RWEB-022", "RWEB-023", "RWEB-024"],
    ["profile-public-web", "profile-public-older-web"])
  func capturedPostsKeepTheirConversationModulesAndBottom(_ contract: String, _ name: String)
    async throws
  {
    let data = try fixture(contract, name)
    let query = QueryIdentity(
      account: AccountID(userID: "viewer"), timeline: .user, owner: "opaque-subject",
      child: "replies")
    let batch = try await TimelineNormalizer.normalize(
      data, profile: profile,
      context: NormalizationContext(
        query: query, direction: name == "profile-public-web" ? .refresh : .append,
        responseRevision: "fixture"))
    #expect(!batch.entities.posts.isEmpty)
    if contract == "RWEB-023", name == "profile-public-older-web" {
      #expect(
        batch.patch.instructions.contains { if case .addToModule = $0 { true } else { false } })
    }
    #expect(batch.patch.cursors[.bottom] != nil)
    #expect(!batch.issues.contains { $0.reason == .unknownType || $0.reason == .missingIdentity })
  }
}
