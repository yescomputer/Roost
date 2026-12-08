import RoostContracts
import RoostIdentity
import Testing

struct NotificationFilterFormMatrixTests {
  enum Field: String, Sendable, CaseIterable {
    case keyword
    case surfaces = "mute_surfaces"
    case options = "mute_options"
    case duration
  }
  enum Input: Sendable, CaseIterable {
    case normal, empty, missing, null, unknown, unicode, overlong, duplicate, tag, mention, boundary
  }
  @Test(arguments: Field.allCases, Input.allCases)
  func everyFormFieldRejectsMissingAndInvalidValuesAtTheReviewedBoundary(
    _ field: Field, _ input: Input
  ) throws {
    let record = try #require(EndpointRegistry.bundled.reviewed(.rweb088Web1))
    var values: [String: JSONValue] = [
      "keyword": .string("tamarisk"),
      "mute_surfaces": .string("notifications,home_timeline,tweet_replies"),
      "mute_options": .string("exclude_following_accounts"), "duration": .string("86400000"),
    ]
    var succeeds = true
    if input == .missing {
      values[field.rawValue] = nil
      succeeds = false
    } else if input == .null {
      values[field.rawValue] = .null
      succeeds = false
    } else {
      let value: String
      switch (field, input) {
      case (_, .normal): value = values[field.rawValue]?.stringValue ?? ""
      case (.keyword, .empty), (.surfaces, .empty):
        value = ""
        succeeds = false
      case (.options, .empty), (.duration, .empty): value = ""
      case (.keyword, .unknown): value = "from:x"
      case (.keyword, .unicode): value = "松树🌲"
      case (.keyword, .overlong):
        value = String(repeating: "a", count: 141)
        succeeds = false
      // Syntactically legal; the service tests reject a duplicate current row.
      case (.keyword, .duplicate): value = "tamarisk"
      case (.keyword, .tag): value = "#tamarisk"
      case (.keyword, .mention): value = "@tamarisk"
      case (.keyword, .boundary): value = String(repeating: "a", count: 140)
      case (.options, .duplicate):
        value = "exclude_following_accounts,exclude_following_accounts"
        succeeds = false
      case (.duration, .duplicate):
        value = "86400000,86400000"
        succeeds = false
      case (.surfaces, .duplicate):
        value = "notifications,notifications"
        succeeds = false
      case (.surfaces, .boundary): value = "notifications"
      case (.options, .boundary): value = ""
      case (.duration, .boundary): value = "2592000000"
      default:
        value =
          input == .overlong
          ? String(repeating: "x", count: 1025)
          : input == .tag
            ? "#tag" : input == .mention ? "@user" : input == .unicode ? "未来" : "Future"
        succeeds = false
      }
      values[field.rawValue] = .string(value)
    }
    if succeeds {
      _ = try record.variables(adding: values)
    } else {
      #expect(throws: ReviewedEndpointError.self) { try record.variables(adding: values) }
    }
  }
}
