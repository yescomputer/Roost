import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

struct ProfileRelationshipTests {
  @Test(arguments: [
    "friendshiplookup-success-synthetic", "friendshiplookup-missing-synthetic",
    "friendshiplookup-error-synthetic",
  ])
  func registeredRelationshipFixtures(_ name: String) throws {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/ProfileRelations"))
    let body = try #require(try JSONValue.parse(Data(contentsOf: url)).at(["payload"]))
    let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-owner"), sessionGeneration: 1)
    let target = UserIdentity(userID: "SYNTHETIC-target")
    if name.contains("success") {
      let value = try ProfileRelationship.decode(body, owner: owner, target: target)
      #expect(value.following == true)
      #expect(value.wantRetweets == true)
    } else {
      #expect(throws: (any Error).self) {
        try ProfileRelationship.decode(body, owner: owner, target: target)
      }
    }
  }
}
