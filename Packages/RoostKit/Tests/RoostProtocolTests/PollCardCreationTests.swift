import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

struct PollCardCreationTests {
  private func fixture(_ name: String) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json",
        subdirectory: "Fixtures/PollCreation"))
    return try #require(
      JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url)).at(["payload"]))
  }
  @Test(arguments: [
    "create-card-web", "create-card-roost", "create-card-three-web", "create-card-three-roost",
    "create-card-four-web", "create-card-four-roost",
    "create-card-duration-web", "create-card-duration-roost",
  ])
  func observedCreationConfirmsOnlyTheOpaqueCardIdentity(name: String) throws {
    let body = try fixture(name)
    let card = try PollCardCreation.decode(body, httpStatus: 200)
    #expect(card.cardURI == body.at(["card_uri"])?.stringValue)
    #expect(card.cardURI.hasPrefix("card://synthetic-"))
  }
  @Test(arguments: ["create-card-missing-uri", "create-card-error"])
  func successStatusAloneNeverConfirmsCreation(name: String) throws {
    let body = try fixture(name)
    #expect(throws: PollCardCreationError.unconfirmed) {
      try PollCardCreation.decode(body, httpStatus: 200)
    }
  }
  @Test(arguments: [0, 201, 204, 302, 403, 429, 500])
  func unexpectedHTTPStatusCannotConfirmEvenAnOKBody(status: Int) throws {
    let body = try fixture("create-card-web")
    #expect(throws: PollCardCreationError.unconfirmed) {
      try PollCardCreation.decode(body, httpStatus: status)
    }
  }
  @Test(arguments: [
    "", "card://", "https://example.invalid/card", "javascript:alert(1)",
    "card://has space", "card://has\nnewline", "card://" + String(repeating: "x", count: 2048),
  ])
  func invalidCardIdentityIsNotAReceipt(uri: String) {
    #expect(throws: PollCardCreationError.unconfirmed) {
      try PollCardCreation.decode(
        .object(["status": .string("OK"), "card_uri": .string(uri)]), httpStatus: 200)
    }
  }
  @Test func graphqlWrappersAndErrorFieldsCannotLookLikeSuccess() throws {
    let body = try fixture("create-card-web")
    #expect(throws: PollCardCreationError.unconfirmed) {
      try PollCardCreation.decode(.object(["data": body]), httpStatus: 200)
    }
    for error in [JSONValue.string("failure"), .object([:]), .array([.object([:])])] {
      var object = try #require(body.objectValue)
      object["errors"] = error
      #expect(throws: PollCardCreationError.unconfirmed) {
        try PollCardCreation.decode(.object(object), httpStatus: 200)
      }
    }
    var object = try #require(body.objectValue)
    object["error"] = .string("failure")
    #expect(throws: PollCardCreationError.unconfirmed) {
      try PollCardCreation.decode(.object(object), httpStatus: 200)
    }
  }
}
