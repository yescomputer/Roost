import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct OwnLikesTests {
  private let profile: NormalizationProfile

  init() throws {
    profile = try NormalizationProfile(
      name: "own-likes", version: 1,
      timelinePath: ["user", "result", "timeline", "timeline"], indexUnit: .unicodeScalar)
  }

  private let account = AccountID(userID: "viewer")
  private func context(owner: String = "viewer", direction: LoadDirection = .refresh)
    -> NormalizationContext
  {
    NormalizationContext(
      query: QueryIdentity(account: account, timeline: .likes, owner: owner),
      direction: direction, responseRevision: "fixture")
  }
  @Test(arguments: ["likes-empty-web", "likes-nonempty-synthetic"])
  func successfulRefreshReplacesOnlyTheOwnAccountList(_ name: String) async throws {
    let batch = try await OwnLikesNormalizer.normalize(
      fixture(name), profile: profile, context: context())
    #expect(batch.patch.instructions.first == .clear)
    #expect(batch.entities.posts.count == (name == "likes-empty-web" ? 0 : 1))
    #expect(!batch.issues.contains { $0.reason == .unknownType || $0.reason == .missingIdentity })
    if name == "likes-nonempty-synthetic" {
      #expect(
        batch.patch.cursors[.bottom]
          == .value(
            TimelineCursor(token: "synthetic-next", context: "own-likes:viewer")))
      let page = try await OwnLikesNormalizer.normalize(
        fixture(name), profile: profile, context: context(direction: .append))
      #expect(!page.patch.instructions.contains(.clear))
    }
  }
  @Test func capturedLikedPostAndEmptyOlderPageKeepTheOwnerCursorAndViewerState() async throws {
    let first = try await OwnLikesNormalizer.normalize(
      fixture("likes-nonempty-web"), profile: profile, context: context())
    #expect(first.entities.posts.count == 1)
    #expect(first.patch.instructions.first == .clear)
    #expect(first.entities.postViewers.first?.fields[.liked] == .value(true))
    #expect(!first.issues.contains { $0.reason == .unknownType || $0.reason == .missingIdentity })
    guard case .value(let bottom)? = first.patch.cursors[.bottom] else {
      Issue.record("The captured first page must retain its observed Bottom cursor")
      return
    }
    #expect(bottom.context == "own-likes:viewer" && !bottom.token.isEmpty)
    let older = try await OwnLikesNormalizer.normalize(
      fixture("likes-older-empty-web"), profile: profile, context: context(direction: .append))
    #expect(older.entities.posts.isEmpty)
    #expect(!older.patch.instructions.contains(.clear))
    guard case .value(let next)? = older.patch.cursors[.bottom] else {
      Issue.record("The empty older page still supplies a cursor, not a terminal marker")
      return
    }
    #expect(next.context == bottom.context && !next.token.isEmpty)
    // The captured empty page repeats its cursor. TimelineStore's existing no-progress
    // guard stops further append attempts; this is not a server termination instruction.
    #expect(next == bottom)
  }
  @Test func unavailableOrAnotherOwnersResponseNeverClearsTheCachedList() async throws {
    await #expect(throws: NormalizationError.missingTimeline) {
      try await OwnLikesNormalizer.normalize(
        fixture("likes-unavailable-synthetic"), profile: profile, context: context())
    }
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await OwnLikesNormalizer.normalize(
        fixture("likes-empty-web"), profile: profile, context: context(owner: "another"))
    }
    let mismatch: JSONValue = .object([
      "user": .object([
        "result": .object(["__typename": .string("User"), "rest_id": .string("another")])
      ])
    ])
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await OwnLikesNormalizer.normalize(mismatch, profile: profile, context: context())
    }
  }
  private func fixture(_ name: String) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/RWEB-040"))
    let value = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    return try #require(value.at(["payload", "data"]))
  }
}
