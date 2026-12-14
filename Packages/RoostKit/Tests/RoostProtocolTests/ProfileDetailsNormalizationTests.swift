import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct ProfileDetailsNormalizationTests {
  let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-owner"), sessionGeneration: 1)
  let target = UserIdentity(userID: "SYNTHETIC-target")
  static func relationship(
    _ following: JSONValue? = .bool(true), _ retweets: JSONValue? = .bool(true)
  ) -> JSONValue {
    var source: [String: JSONValue] = ["id_str": .string("SYNTHETIC-owner")]
    source["following"] = following
    source["want_retweets"] = retweets
    return .array([
      .object([
        "relationship": .object([
          "source": .object(source), "target": .object(["id_str": .string("SYNTHETIC-target")]),
        ])
      ])
    ])
  }
  @Test(arguments: [JSONValue.bool(true), .bool(false), .null, .string("true"), .integer(1)])
  func relationshipBooleansRemainTriState(_ wire: JSONValue) throws {
    let value = try ProfileRelationship.decode(
      Self.relationship(wire, wire), owner: owner, target: target)
    #expect(value.following == wire.boolValue && value.wantRetweets == wire.boolValue)
    let missing = try ProfileRelationship.decode(
      Self.relationship(nil, nil), owner: owner, target: target)
    #expect(missing.following == nil && missing.wantRetweets == nil)
  }
  @Test func relationshipRejectsWrongSourceTargetAndRoot() throws {
    for body in [
      JSONValue.object([:]), .array([]), .array([.null]), .array([Self.relationship()]),
      .array([.object(["errors": .array([.object(["code": .integer(88)])])])]),
    ] {
      #expect(throws: (any Error).self) {
        try ProfileRelationship.decode(body, owner: owner, target: target)
      }
    }
    #expect(throws: (any Error).self) {
      try ProfileRelationship.decode(
        Self.relationship(),
        owner: AccountRef(id: AccountID(userID: "SYNTHETIC-other"), sessionGeneration: 1),
        target: target)
    }
    #expect(throws: (any Error).self) {
      try ProfileRelationship.decode(
        Self.relationship(), owner: owner, target: UserIdentity(userID: "SYNTHETIC-other"))
    }
  }
  static func about(_ profile: [String: JSONValue] = [:], extra: [String: JSONValue] = [:])
    -> JSONValue
  {
    .object([
      "user_result_by_screen_name": .object([
        "result": .object(
          [
            "__typename": .string("User"), "rest_id": .string("SYNTHETIC-target"),
            "core": .object(["screen_name": .string("synthetic")]),
            "about_profile": .object(profile),
          ].merging(extra) { _, new in new })
      ])
    ])
  }
  @Test(arguments: [
    "account_based_in", "created_country_accurate", "location_accurate", "source",
    "username_changes", "learn_more_url",
  ])
  func aboutMissingNullWrongTypeAndNewValuesNeverInventFields(_ field: String) throws {
    let valid: JSONValue
    switch field {
    case "created_country_accurate", "location_accurate": valid = .bool(true)
    case "username_changes": valid = .object(["count": .string("0")])
    case "learn_more_url": valid = .string("https://example.invalid/help")
    default: valid = .string("SYNTHETIC-new-value")
    }
    let known = try AccountAbout.decode(
      Self.about([field: valid]), user: target, username: "SYNTHETIC")
    for value in [JSONValue.null, .array([]), .integer(3)] {
      let partial = try AccountAbout.decode(
        Self.about([field: value]), user: target, username: "synthetic")
      #expect(partial.preservingKnown(known) == known)
    }
    let missing = try AccountAbout.decode(Self.about(), user: target, username: "synthetic")
    #expect(missing.preservingKnown(known) == known)
    #expect(
      missing.usernameChanges == nil && missing.blueVerified == nil
        && missing.countryAccurate == nil)
    if field == "username_changes" { #expect(known.usernameChanges == 0) }
    if field == "source" { #expect(known.source == "SYNTHETIC-new-value") }
  }
  @Test(arguments: [
    "created_at", "is_blue_verified", "verified", "is_identity_verified", "verified_since_msec",
  ])
  func aboutVerificationAndCreationMissingTypesStayUnknown(_ field: String) throws {
    for input in [JSONValue.null, .array([]), .integer(-1), .object([:])] {
      var extra: [String: JSONValue] = [:]
      switch field {
      case "created_at":
        extra["core"] = .object(["screen_name": .string("synthetic"), "created_at": input])
      case "verified": extra["verification"] = .object(["verified": input])
      case "is_identity_verified":
        extra["verification_info"] = .object(["is_identity_verified": input])
      case "verified_since_msec":
        extra["verification_info"] = .object(["reason": .object(["verified_since_msec": input])])
      default: extra[field] = input
      }
      let result = try AccountAbout.decode(
        Self.about(extra: extra), user: target, username: "synthetic")
      #expect(
        result.createdAt == nil && result.blueVerified == nil && result.verified == nil
          && result.identityVerified == nil && result.verifiedSince == nil)
    }
  }
  @Test(arguments: [
    "http://example.invalid", "javascript:alert(1)", "file:///tmp/a",
    "https://user:pass@example.invalid", "https://example.invalid:8443", "//example.invalid",
    "https://",
  ])
  func aboutExternalLinksRejectUntrustedShapes(_ link: String) {
    #expect(AccountAbout.safeLink(link) == nil)
    #expect(AccountAbout.safeLink("https://example.invalid/help")?.host == "example.invalid")
  }
  @Test(arguments: [
    JSONValue.integer(0), .integer(1), .integer(3), .integer(7), .null, .string("7"), .integer(-1),
  ])
  func followingContextTotalIsNeverThePreviewLength(_ count: JSONValue) throws {
    let user: JSONValue = .object([
      "id_str": .string("SYNTHETIC-person"), "name": .string("SYNTHETIC Person"),
      "screen_name": .string("synthetic"),
    ])
    let page = try FollowingContextPage.decode(
      .object([
        "users": .array([user, user]), "total_count": count, "next_cursor_str": .string("0"),
      ]), owner: owner, target: target)
    #expect(page.users.count == 1)
    #expect(
      page.totalCount
        == count.integerValue.flatMap(Int.init(exactly:)).flatMap { $0 >= 0 ? $0 : nil })
    #expect(page.nextCursor == nil)
    let next = try FollowingContextPage.decode(
      .object(["users": .array([]), "next_cursor_str": .string("SYNTHETIC-cursor/+==")]),
      owner: owner, target: target)
    #expect(next.nextCursor == "SYNTHETIC-cursor/+==" && next.totalCount == nil)
  }
  /// A listed person, an empty list, an unavailable person with only an ID, and one person
  /// listed partially and then in full never fabricate a user or a total.
  @Test(arguments: ["nonempty", "empty", "unavailable", "duplicate"])
  func followingContextShapesNeverFabricateAUserOrCount(_ shape: String) throws {
    let full: JSONValue = .object([
      "id_str": .string("SYNTHETIC-person"), "name": .string("SYNTHETIC Person"),
      "screen_name": .string("synthetic"),
    ])
    let partial: JSONValue = .object(["id_str": .string("SYNTHETIC-person")])
    let users: [JSONValue] =
      switch shape {
      case "empty": []
      case "unavailable": [partial]
      case "duplicate": [partial, full]
      default: [full]
      }
    let page = try FollowingContextPage.decode(
      .object(["users": .array(users)]), owner: owner, target: target)
    #expect(page.users.count == (shape == "empty" ? 0 : 1))
    #expect(page.totalCount == nil)
    if shape == "duplicate" {
      #expect(page.users.first?.username == .value("synthetic"))
    }
  }
  @Test(arguments: [
    JSONValue.object([:]), .object(["users": .null]), .object(["users": .string("SYNTHETIC")]),
    .object(["users": .array([.null])]),
    .object(["errors": .array([.object(["code": .integer(34)])])]),
  ])
  func malformedContextIsNotAnEmptySuccess(_ body: JSONValue) {
    #expect(throws: (any Error).self) {
      try FollowingContextPage.decode(body, owner: owner, target: target)
    }
  }
  @Test(arguments: ["verified", "known", "followers", "following"])
  func directoryRootsAreCheckedAndTerminationIsIndependentOfCursorEntries(_ directory: String)
    async throws
  {
    let query = QueryIdentity(
      account: owner.id, timeline: .userDirectory, owner: target.userID, child: directory)
    let profile = try NormalizationProfile(
      name: "SYNTHETIC", version: 1, timelinePath: ["user", "result", "timeline", "timeline"],
      indexUnit: .unicodeScalar)
    let context = NormalizationContext(
      query: query, direction: .refresh, responseRevision: "SYNTHETIC")
    for bad in [JSONValue.null, .object([:]), .object(["user": .null])] {
      await #expect(throws: (any Error).self) {
        try await UserDirectoryNormalizer.normalize(bad, profile: profile, context: context)
      }
    }
    let body: JSONValue = .object([
      "user": .object([
        "result": .object([
          "timeline": .object([
            "timeline": .object([
              "instructions": .array([
                .object([
                  "type": .string("TimelineTerminateTimeline"), "direction": .string("Bottom"),
                ]), .object(["type": .string("TimelineAddEntries"), "entries": .array([])]),
              ])
            ])
          ])
        ])
      ])
    ])
    let batch = try await UserDirectoryNormalizer.normalize(
      body, profile: profile, context: context)
    #expect(batch.patch.instructions.contains(.terminate(.append)))
  }
}
