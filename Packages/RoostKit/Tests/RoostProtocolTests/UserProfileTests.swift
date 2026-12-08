import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct UserProfileTests {
  @Test(arguments: [
    JSONValue.integer(1_600_000_000_123), .integer(0), .null, .integer(-1), .integer(Int64.max),
    .string("not-a-timestamp"), .bool(false),
  ])
  func millisecondCreationDateIsBoundedAndNeverFallsBackFromAnExplicitModernValue(raw: JSONValue)
    throws
  {
    let value: JSONValue = .object([
      "user": .object([
        "result": .object([
          "__typename": .string("User"), "rest_id": .string("SYNTHETIC-reader"),
          "core": .object([
            "created_at_ms": raw, "created_at": .string("Mon Oct 05 12:00:00 +0000 2026"),
          ]),
        ])
      ])
    ])
    let user = try #require(
      UserProfileNormalizer.normalize(
        value, profile: profile, context: context(.user, owner: "SYNTHETIC-reader")
      ).entities.users.first)
    if let ms = raw.integerValue, ms >= 0, ms < 2_000_000_000_000 {
      #expect(user.joinedAt == .value(Date(timeIntervalSince1970: Double(ms) / 1000)))
    } else {
      #expect(user.joinedAt == (raw == .null ? .null : .missing))
    }
  }

  @Test func sectionCursorCannotCollideWithAnOpaqueIdentityContainingDelimiters() {
    let disguised = UserIdentity(userID: "subject:section:replies")
    let subject = UserIdentity(userID: "subject")
    #expect(
      UserProfileNormalizer.cursorContext(disguised)
        != UserProfileNormalizer.cursorContext(subject, section: "replies"))
    #expect(
      UserProfileNormalizer.cursorContext(subject, section: "media", filter: "photos")
        != UserProfileNormalizer.cursorContext(subject, section: "media", filter: "videos"))
  }
  @Test func unavailableIDLookupKeepsOnlyTheRequestedIdentity() throws {
    let response: JSONValue = .object([
      "user": .object(["result": .object(["__typename": .string("UserUnavailable")])])
    ])
    let batch = try UserProfileNormalizer.normalize(
      response, profile: profile, context: context(.user, owner: "opaque-subject"))
    #expect(batch.entities.users.first?.id.userID == "opaque-subject")
    #expect(batch.entities.users.first?.visibility == .value(.unavailable(nil)))
    #expect(throws: NormalizationError.malformedInstructions) {
      try UserProfileNormalizer.normalize(
        response, profile: profile, context: context(.userName, owner: "old_handle"))
    }
  }
  /// A suspended account found by its handle carries its ID but no handle.
  @Test func unavailableHandleLookupWithAnIDIsAccepted() throws {
    let response: JSONValue = .object([
      "user": .object([
        "result": .object([
          "__typename": .string("UserUnavailable"), "rest_id": .string("opaque-subject"),
        ])
      ])
    ])
    let batch = try UserProfileNormalizer.normalize(
      response, profile: profile, context: context(.userName, owner: "old_handle"))
    #expect(batch.entities.users.first?.id.userID == "opaque-subject")
  }
  @Test func completeProfileUsesModernFieldsAndPreservesNullAndMissing() throws {
    let value = try JSONDecoder().decode(
      JSONValue.self,
      from: Data(
        #"{"user":{"result":{"__typename":"User","rest_id":"reader","banner":{"image_url":"https://pbs.twimg.com/profile_banners/reader/1"},"location":{"location":"上海 · Oslo"},"website":{"url":"https://example.com/主页"},"core":{"created_at":"Mon Oct 05 12:00:00 +0000 2026"},"privacy":{"protected":true},"legacy":{"profile_banner_url":"javascript:bad()","location":"old","url":"https://old.invalid/","protected":false}}}}"#
          .utf8))
    let batch = try UserProfileNormalizer.normalize(
      value, profile: profile, context: context(.user, owner: "reader"))
    let user = try #require(batch.entities.users.first)
    #expect(
      user.bannerURL == .value(URL(string: "https://pbs.twimg.com/profile_banners/reader/1")!))
    #expect(user.location == .value("上海 · Oslo"))
    #expect(user.website == .value(URL(string: "https://example.com/主页")!))
    #expect(user.protected == .value(true))
    guard case .value = user.joinedAt else {
      Issue.record("Expected the stated join date")
      return
    }
    #expect(batch.issues.contains { $0.reason == .aliasConflict })
    let empty = try JSONDecoder().decode(
      JSONValue.self,
      from: Data(
        #"{"user":{"result":{"__typename":"User","rest_id":"reader","banner":{"image_url":null},"website":{"url":"javascript:alert(1)"},"privacy":{"protected":null}}}}"#
          .utf8))
    let cleared = try #require(
      UserProfileNormalizer.normalize(
        empty, profile: profile, context: context(.user, owner: "reader")
      ).entities.users.first)
    #expect(cleared.bannerURL == .null)
    #expect(cleared.location == .missing)
    #expect(cleared.joinedAt == .missing)
    #expect(cleared.website == .missing)
    #expect(cleared.protected == .null)
    let absent = try JSONDecoder().decode(
      JSONValue.self,
      from: Data(
        #"{"user":{"result":{"__typename":"User","rest_id":"reader","banner":{"image_url":""},"website":{"url":""},"legacy":{"profile_banner_url":"https://example.invalid/old.png","url":"https://example.invalid/old"}}}}"#
          .utf8))
    let noURLs = try #require(
      UserProfileNormalizer.normalize(
        absent, profile: profile, context: context(.user, owner: "reader")
      ).entities.users.first)
    #expect(noURLs.bannerURL == .null && noURLs.website == .null)

  }

  @Test func websiteUsesOnlyItsMatchingSafeExpandedEntity() throws {
    func website(_ entities: String, raw: String = "https://t.co/short") throws -> FieldInput<URL> {
      let json = """
        {"user":{"result":{"__typename":"User","rest_id":"reader",
        "legacy":{"url":"\(raw)"},"profile_bio":{"entities":{"url":{"urls":\(entities)}}}}}}
        """
      return try #require(
        UserProfileNormalizer.normalize(
          JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)),
          profile: profile, context: context(.user, owner: "reader")
        ).entities.users.first
      ).website
    }
    #expect(
      try website(#"[{"url":"https://t.co/short","expanded_url":"https://example.com/profile"}]"#)
        == .value(URL(string: "https://example.com/profile")!))
    for links in [
      #"[{"url":"https://t.co/other","expanded_url":"https://example.com/wrong"}]"#,
      #"[{"url":"https://t.co/short","expanded_url":"javascript:alert(1)"}]"#,
      #"[{"url":"https://t.co/short","expanded_url":"https://user:password@example.com/"}]"#,
      #"[{"url":"https://t.co/short","expanded_url":"https://one.invalid"},{"url":"https://t.co/short","expanded_url":"https://two.invalid"}]"#,
    ] {
      #expect(try website(links) == .value(URL(string: "https://t.co/short")!))
    }
    #expect(try website("[]", raw: "") == .null)
    // This exact entity shape already exists in a reviewed, redacted native detail response.
    let url = try #require(
      Bundle.module.url(
        forResource: "article-native", withExtension: "json", subdirectory: "Fixtures/Reading"))
    let capture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    let links = try #require(
      capture.at([
        "payload", "core", "user_results", "result", "profile_bio", "entities", "url", "urls",
      ])?.arrayValue)
    #expect(
      !links.isEmpty && links.allSatisfy { $0.at(["url"]) != nil && $0.at(["expanded_url"]) != nil }
    )
  }

  @Test(arguments: [TimelineKind.userLookupID, .userLookup])
  func directLookupRejectsAnotherIdentityBeforeCommit(_ timeline: TimelineKind) throws {
    let value: JSONValue = .object([
      "user": .object([
        "result": .object([
          "__typename": .string("User"), "rest_id": .string("synthetic-target"),
          "core": .object(["screen_name": .string("synthetic_handle")]),
        ])
      ])
    ])
    let target = timeline == .userLookupID ? "synthetic-target" : "SYNTHETIC_HANDLE"
    #expect(
      try UserProfileNormalizer.normalize(
        value, profile: profile,
        context: context(timeline, owner: target)
      ).entities.users.count == 1)
    #expect(throws: NormalizationError.unexpectedIdentity) {
      try UserProfileNormalizer.normalize(
        value, profile: profile,
        context: context(timeline, owner: "another-user"))
    }
  }

  @Test(arguments: [
    "profile-web", "profile-web-2", "profile-roost-1", "profile-roost-2", "profile-public-roost-1",
    "profile-public-roost-2",
  ])
  func capturedProfilesKeepTheOpaqueIdentity(_ name: String) throws {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/XGQL-439")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    let data = try #require(fixture.at(["payload", "data"]))
    let userID = try #require(data.at(["user", "result", "rest_id"])?.stringValue)
    let batch = try UserProfileNormalizer.normalize(
      data, profile: profile, context: context(.user, owner: userID))
    try #require(batch.entities.users.count == 1)
    #expect(batch.entities.users[0].id.userID == userID)
    #expect(batch.entities.users[0].name == .value("[redacted]"))
    #expect(!batch.issues.contains { $0.reason == .missingIdentity })
  }

  @Test(arguments: [
    "profile-id-web-1", "profile-id-web-2", "profile-id-web-3", "profile-id-roost-1",
    "profile-id-roost-2", "profile-id-roost-3",
  ])
  func capturedIDProfilesValidateTheirRequestedOpaqueID(_ name: String) throws {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/XGQL-438")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    let data = try #require(fixture.at(["payload", "data"]))
    let id = try #require(data.at(["user", "result", "rest_id"])?.stringValue)
    let batch = try UserProfileNormalizer.normalize(
      data, profile: profile, context: context(.user, owner: id))
    try #require(batch.entities.users.count == 1)
    #expect(batch.entities.users[0].id.userID == id)
    // The profile's post count as X shows it, kept like its follow counts.
    let posts = try #require(data.at(["user", "result", "tweet_counts", "tweets"])?.integerValue)
    #expect(batch.entities.users[0].posts == .value(try #require(Int(exactly: posts))))
    #expect(!batch.issues.contains { $0.reason == .missingIdentity })
    #expect(throws: NormalizationError.unexpectedIdentity) {
      try UserProfileNormalizer.normalize(
        data, profile: profile, context: context(.user, owner: "unrelated-id"))
    }
  }

  @Test(arguments: ["profile-web", "profile-roost-1", "profile-roost-2"])
  func capturedOwnPostsKeepSuggestionsAndSetupCardsSeparate(_ name: String) async throws {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/RWEB-006")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    let data = try #require(fixture.at(["payload", "data"]))
    let profile = try NormalizationProfile(
      name: "profile-posts", version: 1,
      timelinePath: ["user", "result", "timeline", "timeline"], indexUnit: .unicodeScalar)
    let batch = try await TimelineNormalizer.normalize(
      data, profile: profile, context: context(.user, owner: "synthetic"))
    #expect(batch.entities.posts.isEmpty)
    #expect(batch.entities.users.count == 3)
    var tiles = 0
    for instruction in batch.patch.instructions {
      if case .pin(let entry) = instruction, case .module(let children) = entry.content {
        tiles += children.filter { if case .tile = $0.content { true } else { false } }.count
      }
    }
    #expect(tiles == 5, "\(batch.issues)")
    #expect(!batch.issues.contains { $0.reason == .unknownType || $0.reason == .missingIdentity })
  }

  @Test(arguments: [
    "profile-public-web-1", "profile-public-web-2", "profile-public-roost-1",
    "profile-public-roost-2",
  ])
  func capturedPublicProfilePagesKeepNonemptyPostsAndBothCursors(_ name: String) async throws {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/RWEB-006")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    let data = try #require(fixture.at(["payload", "data"]))
    let profile = try NormalizationProfile(
      name: "profile-posts", version: 1,
      timelinePath: ["user", "result", "timeline", "timeline"], indexUnit: .unicodeScalar)
    let batch = try await TimelineNormalizer.normalize(
      data, profile: profile, context: context(.user, owner: "synthetic"))
    #expect(batch.entities.posts.count >= 20)
    #expect(batch.patch.cursors[.top] != nil)
    #expect(batch.patch.cursors[.bottom] != nil)
    #expect(!batch.issues.contains { $0.reason == .missingIdentity || $0.reason == .unknownType })
  }

  @Test func setupCardsKeepTitlesAndRejectExecutableLinks() async throws {
    let data = try JSONDecoder().decode(
      JSONValue.self,
      from: Data(
        #"{"timeline":{"instructions":[{"type":"TimelineAddEntries","entries":[{"entryId":"card","sortIndex":"1","content":{"__typename":"TimelineTimelineItem","itemContent":{"__typename":"TimelineTile","content":{"contentType":"TimelineTileContentCallToAction","text":"Check profile"},"url":{"url":"javascript:alert(1)"}}}}]}]}}"#
          .utf8))
    let profile = try NormalizationProfile(
      name: "cards", version: 1, timelinePath: ["timeline"], indexUnit: .unicodeScalar)
    let batch = try await TimelineNormalizer.normalize(
      data, profile: profile, context: context(.user, owner: "1"))
    guard case .add(let entries) = batch.patch.instructions.first,
      case .item(.tile(let title, let link)) = entries.first?.content
    else {
      Issue.record("Expected a non-post card")
      return
    }
    #expect(title == "Check profile")
    #expect(link == nil)
  }
  private let profile: NormalizationProfile
  private let response: JSONValue

  init() throws {
    profile = try NormalizationProfile(
      name: "profile", version: 1,
      timelinePath: ["user", "result"], indexUnit: .unicodeScalar)
    response = try JSONDecoder().decode(
      JSONValue.self,
      from: Data(
        #"{"user":{"result":{"__typename":"User","rest_id":"90071992547409931234","core":{"name":"Synthetic Reader","screen_name":"Reader"},"profile_bio":{"description":"A synthetic bio"},"relationship_counts":{"followers":0,"following":2},"tweet_counts":{"tweets":12}}}}"#
          .utf8))
  }

  private func context(_ timeline: TimelineKind, owner: String) -> NormalizationContext {
    NormalizationContext(
      query: QueryIdentity(account: AccountID(userID: "viewer"), timeline: timeline, owner: owner),
      direction: .refresh, responseRevision: "fixture")
  }

  @Test func userLookupValidatesTheRequestedIdentityAndPinsOneHeader() throws {
    let batch = try UserProfileNormalizer.normalize(
      response, profile: profile, context: context(.userName, owner: "reader"))
    try #require(batch.entities.users.count == 1)
    #expect(batch.entities.users[0].id.userID == "90071992547409931234")
    #expect(batch.entities.users[0].followers == .value(0))
    #expect(batch.entities.users[0].posts == .value(12))
    guard case .pin(let header) = batch.patch.instructions.first else {
      Issue.record("A profile must have one independently identified header")
      return
    }
    #expect(header.id.entryID == UserProfileNormalizer.headerEntryID)
    #expect(throws: NormalizationError.unexpectedIdentity) {
      try UserProfileNormalizer.normalize(
        response, profile: profile, context: context(.user, owner: "another-id"))
    }
    #expect(throws: NormalizationError.unexpectedIdentity) {
      try UserProfileNormalizer.normalize(
        response, profile: profile, context: context(.userName, owner: "another_name"))
    }
  }

  @Test func combiningKeepsRecommendationsSeparateAndRejectsAnotherQuery() throws {
    let context = context(.userName, owner: "reader")
    let header = try UserProfileNormalizer.normalize(response, profile: profile, context: context)
    var users = EntityDelta()
    let recommended = UserIdentity(userID: "suggested-user")
    users.users = [
      UserPatch(id: recommended, fetchedAt: Date()),
      UserPatch(id: header.entities.users[0].id, fetchedAt: Date()),
    ]
    let recommendation = TimelineEntry(
      id: EntryIdentity(query: context.query, entryID: "suggestion"), sortIndex: "1",
      content: .item(.user(recommended)))
    let timeline = NormalizedBatch(
      entities: users,
      patch: TimelinePatch(
        query: context.query, direction: .refresh,
        instructions: [.add([recommendation])],
        cursors: [.bottom: .value(TimelineCursor(token: "opaque"))]), issues: [])
    let combined = try UserProfileNormalizer.combining(header, with: timeline, reset: true)
    #expect(combined.entities.users.count == 2)
    #expect(combined.entities.users.last?.name == .value("Synthetic Reader"))
    #expect(combined.patch.instructions.count == 3)
    #expect(
      combined.patch.cursors[.bottom]
        == .value(
          TimelineCursor(
            token: "opaque",
            context: UserProfileNormalizer.cursorContext(header.entities.users[0].id))))
    let other = NormalizedBatch(
      entities: users,
      patch: TimelinePatch(
        query: QueryIdentity(account: AccountID(userID: "other"), timeline: .user),
        direction: .refresh, instructions: []), issues: [])
    #expect(throws: NormalizationError.unexpectedIdentity) {
      try UserProfileNormalizer.combining(header, with: other, reset: false)
    }
  }
}
