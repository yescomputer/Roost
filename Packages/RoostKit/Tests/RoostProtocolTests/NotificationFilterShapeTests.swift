import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

struct NotificationFilterShapeTests {
  enum Parser: Sendable, CaseIterable { case keywords, discouraged, quality, advanced, community }
  enum Shape: Sendable, CaseIterable {
    case valid, empty, missing, null, wrongType, duplicate, businessError, partial, unknownEnum,
      truncated
  }
  @Test(arguments: Parser.allCases, Shape.allCases)
  func everyParserUsesTheActualWireTreeForEveryShape(_ parser: Parser, _ shape: Shape) throws {
    if shape == .truncated {
      #expect(throws: (any Error).self) { try JSONValue.parse(Data("{\"muted_keywords\":[".utf8)) }
      return
    }
    let key: String
    var payload: JSONValue
    let succeeds: Bool
    switch parser {
    case .keywords:
      key = "muted_keywords"
      var row = NotificationFilterNormalizationTests.keyword
      if shape == .partial { row["mute_options"] = nil }
      if shape == .unknownEnum { row["mute_surfaces"] = .array([.string("Future")]) }
      payload = .object([
        key: .array(
          shape == .empty
            ? [] : shape == .duplicate ? [.object(row), .object(row)] : [.object(row)])
      ])
      succeeds = [.valid, .empty, .partial, .unknownEnum].contains(shape)
    case .discouraged:
      key = "discouraged_keywords"
      payload = .object([
        key: .array(
          shape == .empty
            ? []
            : shape == .duplicate
              ? [.string("the"), .string("the")]
              : shape == .partial ? [.string("the"), .null] : [.string("the")]),
        "lang": .string(shape == .unknownEnum ? "Future-language" : "en"),
      ])
      succeeds = [.valid, .empty, .duplicate, .unknownEnum].contains(shape)
    case .quality:
      key = QualityFilterSetting.field
      payload = .object([key: .string(shape == .unknownEnum ? "Future" : "enabled")])
      if shape == .duplicate {
        payload = try JSONValue.parse(
          Data(
            "{\"universal_quality_filtering_enabled\":\"enabled\",\"universal_quality_filtering_enabled\":\"disabled\"}"
              .utf8))
      }
      succeeds = [.valid, .duplicate].contains(shape)
      if shape == .empty || shape == .partial { payload = .object([:]) }
    case .advanced:
      key = "filter_new_users"
      var fields = Dictionary(
        uniqueKeysWithValues: AdvancedNotificationFilter.allCases.map {
          ($0.rawValue, JSONValue.bool(true))
        })
      if shape == .partial { fields[key] = nil }
      if shape == .unknownEnum { fields[key] = .string("Future") }
      payload = .object(shape == .empty ? [:] : fields)
      // JSONValue's wire parser preserves the first duplicate object key, as documented globally.
      if shape == .duplicate {
        let text = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
        payload = try JSONValue.parse(Data(("{\"filter_new_users\":true," + text.dropFirst()).utf8))
      }
      succeeds = [.valid, .duplicate].contains(shape)
    case .community:
      key = "notification_settings"
      let row: JSONValue = .object([
        "notification_type": .string("PinnedTweet"),
        "notification_setting": .string(shape == .unknownEnum ? "Future" : "Enabled"),
      ])
      payload = .object([
        key: .array(
          shape == .empty
            ? []
            : shape == .duplicate
              ? [
                row,
                .object([
                  "notification_type": .string("PinnedTweet"),
                  "notification_setting": .string("Disabled"),
                ]),
              ] : [row])
      ])
      succeeds = [.valid, .empty, .unknownEnum].contains(shape)
      if shape == .partial {
        payload = .object([key: .array([.object(["notification_type": .string("PinnedTweet")])])])
      }
    }
    if shape == .missing { payload = .object([:]) }
    if shape == .null { payload = .object([key: .null]) }
    if shape == .wrongType { payload = .object([key: .bool(false)]) }
    if shape == .businessError {
      var fields = payload.objectValue ?? [:]
      fields["errors"] = .array([.object(["code": .integer(186)])])
      payload = .object(fields)
    }
    if parser == .community, shape != .businessError {
      payload = .object(["communityResults": .object(["result": payload])])
    }
    func decode() throws {
      switch parser {
      case .keywords:
        let words = try MutedKeyword.list(payload)
        if shape == .partial || shape == .unknownEnum { #expect(words.first?.writable == false) }
      case .discouraged: _ = try NotificationFilterWire.discouraged(payload)
      case .quality: #expect(try QualityFilterSetting.parse(payload))
      case .advanced: _ = try AdvancedNotificationFilters.decode(payload)
      case .community:
        let value = try CommunityNotificationSettings.decode(payload)
        if shape == .unknownEnum || shape == .empty { #expect(value.pinnedTweet == nil) }
      }
    }
    if succeeds { try decode() } else { #expect(throws: (any Error).self) { try decode() } }
  }
}
