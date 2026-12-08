import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

struct ListAppearanceFixtureTests {
  @Test(arguments: [
    "mutelist-success-synthetic", "mutelist-missing-synthetic", "mutelist-error-synthetic",
    "unmutelist-success-synthetic", "unmutelist-missing-synthetic", "unmutelist-error-synthetic",
    "editlistbanner-success-synthetic", "editlistbanner-missing-synthetic",
    "editlistbanner-error-synthetic",
    "deletelistbanner-success-synthetic", "deletelistbanner-missing-synthetic",
    "deletelistbanner-error-synthetic",
    "fetchdownloadsettingallowedquery-success-synthetic",
    "fetchdownloadsettingallowedquery-missing-synthetic",
    "fetchdownloadsettingallowedquery-error-synthetic",
    "searchsafety-success-synthetic", "searchsafety-missing-synthetic",
    "searchsafety-error-synthetic",
  ])
  func enabledWritesUseTheirProductionDecoder(_ name: String) throws {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/SearchLists"))
    let fixture = try JSONValue.parse(Data(contentsOf: url))
    let payload = try #require(fixture.at(["payload"]))
    func parse() throws {
      let data = payload.at(["data"]) ?? payload
      if name.hasPrefix("searchsafety-") {
        try ListAppearanceAcknowledgment.emptySafetyACK(
          status: Int(exactly: payload.at(["status"])?.integerValue ?? -1) ?? -1,
          body: payload.at(["body"])?.stringValue)
      } else if name.hasPrefix("fetchdownload") {
        #expect(try ListAppearanceAcknowledgment.downloadPreference(data))
      } else if name.hasPrefix("editlistbanner-") || name.hasPrefix("deletelistbanner-") {
        _ = try ListAppearance.decode(
          data, owner: AccountID(userID: "SYNTHETIC_OWNER"), listID: "SYNTHETIC_LIST")
      } else {
        try ListAppearanceAcknowledgment.mute(data)
      }
    }
    if name.contains("-success-") {
      try parse()
    } else {
      #expect(throws: (any Error).self) { try parse() }
    }
  }
}
