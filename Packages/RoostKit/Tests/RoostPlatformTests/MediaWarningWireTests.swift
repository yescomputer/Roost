import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

/// The metadata warning shape and its companion fields, loaded from the enabled fixtures.
struct MediaWarningWireTests {
  private static func fixture(_ name: String) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/PhotoAlt")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["contractID"]) == .string("X-MEDIA-02"))
    return try #require(fixture.at(["payload"]))
  }

  @Test(arguments: [
    "warning-empty-web", "warning-error-synthetic", "warning-nonempty-synthetic",
  ])
  func responseFixturesKeepTheirObservedShape(_ name: String) throws {
    let payload = try Self.fixture(name)
    #expect(payload.at(["httpStatus"]) == .integer(200))
    if name == "warning-empty-web" {
      #expect(payload.at(["bodyBytes"]) == .integer(0))
      #expect(payload.at(["warningSent"]) == .bool(true))
    } else if name == "warning-error-synthetic" {
      #expect(payload.at(["json", "errors"]) != nil)
    } else {
      #expect(payload.at(["bodyBytes"]) != .integer(0))
    }
  }

  @Test(arguments: [
    "warning-request-metadata", "warning-request-metadata-alt", "warning-request-clear",
  ])
  func requestFixturesKeepTheObservedBody(_ name: String) throws {
    let payload = try Self.fixture(name)
    let variables = try #require(payload.at(["request", "variables"]))
    #expect(variables.at(["media_id"])?.stringValue != nil)
    switch name {
    case "warning-request-metadata":
      #expect(
        variables.at(["sensitive_media_warning"])?.arrayValue == [
          .string("adult_content"), .string("graphic_violence"), .string("other"),
        ])
      #expect(variables.at(["alt_text"]) == nil)
    case "warning-request-metadata-alt":
      #expect(variables.at(["alt_text", "text"])?.stringValue != nil)
      #expect(variables.at(["sensitive_media_warning"])?.arrayValue == [.string("other")])
    default:
      #expect(variables.at(["sensitive_media_warning"]) == nil)
      #expect(variables.at(["alt_text"]) != nil)
    }
  }
}
