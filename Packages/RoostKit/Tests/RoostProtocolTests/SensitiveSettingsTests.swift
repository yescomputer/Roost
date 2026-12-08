import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

struct SensitiveSettingsTests {
  @Test(arguments: [
    "sensitive-account-success-synthetic", "sensitive-account-missing-synthetic",
    "sensitive-account-error-synthetic", "sensitive-policy-success-synthetic",
    "sensitive-policy-missing-synthetic", "sensitive-policy-error-synthetic",
  ])
  func registeredFixturesExecuteTheirParser(_ name: String) throws {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/SensitiveSettings"))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    let body = try #require(fixture.at(["payload"]))
    if name == "sensitive-account-success-synthetic" {
      #expect(try SensitiveMediaSettings.account(body) == false)
    } else if name == "sensitive-policy-success-synthetic" {
      let value = try SensitiveMediaSettings.policies(body, userID: "SYNTHETIC-owner")
      #expect(value.canAllow == true && value.adult == .warn && value.other == .warn)
      #expect(value.violent == .warn && value.displaySensitiveMedia == nil)
    } else if name.hasPrefix("sensitive-account") {
      #expect(throws: SettingsReadError.self) { try SensitiveMediaSettings.account(body) }
    } else {
      #expect(throws: SettingsReadError.self) {
        try SensitiveMediaSettings.policies(body, userID: "SYNTHETIC-owner")
      }
    }
  }

  @Test(arguments: [JSONValue.null, .string("true"), .integer(1)])
  func malformedDisplaySwitchIsNotFalseOrTrue(_ raw: JSONValue) {
    #expect(throws: SettingsReadError.self) {
      try SensitiveMediaSettings.account(.object(["display_sensitive_media": raw]))
    }
  }

  @Test func eligibilityIsNotTheDisplaySwitchAndUnknownPolicyIsNotAllow() throws {
    let body: JSONValue = .object([
      "viewer": .object([
        "user_results": .object([
          "result": .object([
            "rest_id": .string("SYNTHETIC-owner"),
            "sensitive_media_settings": .object([
              "can_user_allow_sensitive_content": .bool(false),
              "sensitive_media_settings": .object(["view_adult_content": .string("future")]),
            ]),
          ])
        ])
      ])
    ])
    let value = try SensitiveMediaSettings.policies(body, userID: "SYNTHETIC-owner")
    #expect(value.canAllow == false && value.displaySensitiveMedia == nil && value.adult == nil)
    #expect(throws: SettingsReadError.self) {
      try SensitiveMediaSettings.policies(body, userID: "SYNTHETIC-other")
    }
  }
}
