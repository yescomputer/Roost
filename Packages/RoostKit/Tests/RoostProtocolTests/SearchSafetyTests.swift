import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

struct SearchSafetyTests {
  @Test(arguments: [
    "search-safety-success-synthetic", "search-safety-missing-synthetic",
    "search-safety-error-synthetic",
  ])
  func enabledSafetyFixturesExecute(_ name: String) throws {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/SearchLists"))
    let root = try JSONValue.parse(Data(contentsOf: url))
    let payload = try #require(root.at(["payload"]))
    if name == "search-safety-success-synthetic" {
      #expect(
        try SearchSafety.decode(payload) == SearchSafety(optInBlocking: true, optInFiltering: true))
    } else {
      #expect(throws: (any Error).self) { try SearchSafety.decode(payload) }
    }
  }
  @Test(arguments: [true, false], [true, false])
  func preservesBothBooleans(_ blocking: Bool, _ filtering: Bool) throws {
    #expect(
      try SearchSafety.decode(
        .object(["optInBlocking": .bool(blocking), "optInFiltering": .bool(filtering)]))
        == SearchSafety(optInBlocking: blocking, optInFiltering: filtering))
  }
  @Test(
    arguments: [JSONValue.null, .string("false"), .integer(0), .object([:])],
    ["optInBlocking", "optInFiltering"])
  func rejectsIncompleteAndWrongTypes(_ value: JSONValue, _ key: String) {
    var fields: [String: JSONValue] = [
      "optInBlocking": .bool(true), "optInFiltering": .bool(false),
    ]
    fields[key] = value
    #expect(throws: (any Error).self) { try SearchSafety.decode(.object(fields)) }
    fields[key] = nil
    #expect(throws: (any Error).self) { try SearchSafety.decode(.object(fields)) }
  }
}
