import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

struct NotificationFilterNormalizationTests {
  static let keyword: [String: JSONValue] = [
    "id": .string("SYNTHETIC-opaque-90071992547409931234"), "keyword": .string("tamarisk"),
    "mute_surfaces": .array([
      .string("home_timeline"), .string("notifications"), .string("tweet_replies"),
    ]),
    "mute_options": .array([]), "created_at": .string("1792627599028"),
    "valid_from": .null, "valid_until": .string("1792713999023"),
  ]
  static func list(_ rows: [[String: JSONValue]]) -> JSONValue {
    .object(["muted_keywords": .array(rows.map(JSONValue.object))])
  }
  @Test func opaqueKeywordIdentityAndTimestampPresenceStayDistinct() throws {
    let word = try #require(try MutedKeyword.list(Self.list([Self.keyword])).first)
    #expect(word.id == "SYNTHETIC-opaque-90071992547409931234" && word.writable)
    #expect(word.validUntil == 1_792_713_999_023)
    var missing = Self.keyword
    missing["valid_until"] = nil
    #expect(try MutedKeyword.list(Self.list([missing])).first?.expiryKnown == false)
    var forever = Self.keyword
    forever["valid_until"] = .null
    let permanent = try #require(try MutedKeyword.list(Self.list([forever])).first)
    #expect(permanent.expiryKnown && permanent.validUntil == nil)
    #expect(throws: (any Error).self) {
      try MutedKeyword.list(Self.list([Self.keyword, Self.keyword]))
    }
  }
  @Test(arguments: ["created_at", "valid_from", "valid_until"])
  func eachTimeRejectsNonDecimalAndOverflowIndependently(_ field: String) throws {
    for invalid: JSONValue in [
      .string(""), .string("-1"), .string("1.5"), .string("9223372036854775808"),
      .string("253402300800000"), .integer(123), .bool(false), .object([:]),
    ] {
      var copy = Self.keyword
      copy[field] = invalid
      #expect(throws: (any Error).self) { try MutedKeyword.list(Self.list([copy])) }
    }
    var copy = Self.keyword
    copy[field] = nil
    #expect(try MutedKeyword.list(Self.list([copy])).first?.writable == false)
    copy[field] = .null
    let word = try #require(try MutedKeyword.list(Self.list([copy])).first)
    #expect(field == "created_at" ? !word.writable : word.writable)
  }
  @Test(arguments: ["mute_surfaces", "mute_options"])
  func missingNullAndUnknownSetsNeverBecomeExplicitEmpty(_ field: String) throws {
    var copy = Self.keyword
    copy[field] = nil
    #expect(try MutedKeyword.list(Self.list([copy])).first?.writable == false)
    copy[field] = .null
    #expect(try MutedKeyword.list(Self.list([copy])).first?.writable == false)
    copy[field] = .array([.string("unknown-wire-value")])
    #expect(try MutedKeyword.list(Self.list([copy])).first?.writable == false)
    copy[field] = .bool(false)
    #expect(throws: (any Error).self) { try MutedKeyword.list(Self.list([copy])) }
  }
  @Test(arguments: 0..<64, AdvancedNotificationFilter.allCases)
  func everyAdvancedBooleanCombinationAndSingleKeyFlipUsesProductionFormAndDecoder(
    _ bits: Int, _ field: AdvancedNotificationFilter
  ) throws {
    let original = Dictionary(
      uniqueKeysWithValues: AdvancedNotificationFilter.allCases.enumerated().map {
        ($0.element.rawValue, bits & (1 << $0.offset) != 0)
      })
    let decoded = try AdvancedNotificationFilters.decode(
      .object(original.mapValues(JSONValue.bool)))
    let value = try #require(original[field.rawValue] as Bool?)
    let flipped = decoded.changing(field, to: !value)
    #expect(flipped.values == original.merging([field.rawValue: !value]) { _, next in next })
    #expect(
      AdvancedNotificationFilters.form(field, to: !value) == [
        field.rawValue: value ? "false" : "true"
      ])
    #expect(
      try AdvancedNotificationFilters.decode(.object(flipped.values.mapValues(JSONValue.bool)))
        == flipped)
  }
  @Test(arguments: AdvancedNotificationFilter.allCases)
  func eachAdvancedMissingNullAndWrongTypeFailsWithoutDefaultingFalse(
    _ field: AdvancedNotificationFilter
  ) {
    var fields = Dictionary(
      uniqueKeysWithValues: AdvancedNotificationFilter.allCases.map {
        ($0.rawValue, JSONValue.bool(true))
      })
    fields[field.rawValue] = nil
    #expect(throws: (any Error).self) { try AdvancedNotificationFilters.decode(.object(fields)) }
    for invalid: JSONValue in [.null, .string("true"), .integer(1), .array([])] {
      fields[field.rawValue] = invalid
      #expect(throws: (any Error).self) { try AdvancedNotificationFilters.decode(.object(fields)) }
    }
  }
  @Test func qualityUsesClosedEnumAndNeverAcceptsAnErrorAsAValue() {
    for invalid: JSONValue in [
      .null, .bool(false), .string("off"), .string("ENABLED"), .string("Enabled"), .string(""),
    ] {
      #expect(throws: (any Error).self) {
        try QualityFilterSetting.parse(.object([QualityFilterSetting.field: invalid]))
      }
    }
    #expect(throws: (any Error).self) {
      try QualityFilterSetting.parse(
        .object([
          QualityFilterSetting.field: .string("enabled"),
          "errors": .array([.object(["code": .integer(186)])]),
        ]))
    }
  }
  @Test func discouragedUnicodeAndDuplicatesAreInformationalAndMalformedIsNotEmpty() throws {
    let values = try NotificationFilterWire.discouraged(
      .object([
        "discouraged_keywords": .array([
          .string("the"), .string("the"), .string("和"), .string("é"), .string("🙂"),
        ])
      ]))
    #expect(values.count == 4 && values.contains("和"))
    #expect(
      try NotificationFilterWire.discouraged(.object(["discouraged_keywords": .array([])])).isEmpty)
    for bad: JSONValue in [
      .object([:]), .object(["discouraged_keywords": .null]),
      .object(["discouraged_keywords": .bool(false)]),
    ] {
      #expect(throws: (any Error).self) { try NotificationFilterWire.discouraged(bad) }
    }
  }
  /// The joined list shows its first slice even when X offers a further one, lists moderators
  /// and admins, and skips any other row instead of losing the whole list.
  @Test func joinedCommunitiesKeepTheFirstSliceAndEveryMembershipRole() throws {
    func row(_ id: String, role: String?, reason: String? = nil) -> JSONValue {
      var result: [String: JSONValue] = ["id_str": .string(id), "name": .string("Name " + id)]
      result["role"] = role.map(JSONValue.string)
      if let reason {
        result["actions"] = .object([
          "join_action_result": .object(["reason": .string(reason)])
        ])
      }
      return .object(["result": .object(result)])
    }
    let data: JSONValue = .object([
      "viewer": .object([
        "user_results": .object([
          "result": .object([
            "community_memberships_slice": .object([
              "slice_info": .object(["next_cursor": .string("synthetic-cursor")]),
              "items_results": .array([
                row("a", role: "Admin"), row("m", role: "Moderator"), row("b", role: "Member"),
                row("c", role: nil, reason: "ViewerIsMember"), row("x", role: "NonMember"),
                row("a", role: "Admin"),
              ]),
            ])
          ])
        ])
      ])
    ])
    #expect(try JoinedCommunity.inventory(data).map(\.id) == ["a", "m", "b", "c"])
  }
  @Test func communitySettingsCheckOnlyIdentitiesThatAreReadable() throws {
    func payload(_ identity: [String: JSONValue]) -> JSONValue {
      var result = identity
      result["notification_settings"] = .array([
        .object([
          "notification_type": .string("PinnedTweet"), "notification_setting": .string("Enabled"),
        ])
      ])
      return .object(["communityResults": .object(["result": .object(result)])])
    }
    for identity: [String: JSONValue] in [
      [:], ["id_str": .string("SYNTHETIC-community")], ["id": .string("opaque-node")],
      ["id": .string(Data("Community:SYNTHETIC-community".utf8).base64EncodedString())],
    ] {
      #expect(
        try CommunityNotificationSettings.decode(
          payload(identity), communityID: "SYNTHETIC-community"
        ).pinnedTweet == true)
    }
    for identity: [String: JSONValue] in [
      ["id_str": .string("SYNTHETIC-other")],
      ["id": .string(Data("Community:SYNTHETIC-other".utf8).base64EncodedString())],
    ] {
      #expect(throws: (any Error).self) {
        try CommunityNotificationSettings.decode(
          payload(identity), communityID: "SYNTHETIC-community")
      }
    }
  }
  @Test(arguments: [false, true])
  func conflictingCommunityValuesFailInEitherOrderAndUnknownStaysUnknown(_ reversed: Bool) throws {
    func decode(_ rows: [JSONValue]) throws -> CommunityNotificationSettings {
      try CommunityNotificationSettings.decode(
        .object([
          "communityResults": .object(["result": .object(["notification_settings": .array(rows)])])
        ]))
    }
    let enabled: JSONValue = .object([
      "notification_type": .string("PinnedTweet"), "notification_setting": .string("Enabled"),
    ])
    let disabled: JSONValue = .object([
      "notification_type": .string("PinnedTweet"), "notification_setting": .string("Disabled"),
    ])
    #expect(throws: (any Error).self) {
      try decode(reversed ? [disabled, enabled] : [enabled, disabled])
    }
    #expect(
      try decode([
        .object([
          "notification_type": .string("PinnedTweet"), "notification_setting": .string("Future"),
        ])
      ]).pinnedTweet == nil)
    #expect(try decode([]).pinnedTweet == nil)
  }
}
