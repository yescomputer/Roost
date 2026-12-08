import Foundation
import RoostIdentity
import Testing

@testable import RoostNetworking

struct ResponsePathTests {
  @Test func arrayPositionsRemainDistinctFromFieldsAndEachOther() async throws {
    let decoded = try await decode(
      #"{"data":{"items":[]},"errors":[{"code":214,"path":["items",0,"banner"]},{"code":214,"path":["items",1,"banner"]},{"code":214,"path":["items","0","banner"]}]}"#
    )
    let errors = decoded.error.serviceErrors
    #expect(
      errors.map(\.path) == [
        [.field("items"), .index(0), .field("banner")],
        [.field("items"), .index(1), .field("banner")],
        [.field("items"), .field("0"), .field("banner")],
      ])
    let exact = ToleratedServiceError(
      code: 214, path: [.field("items"), .index(0), .field("banner")])
    #expect(errors.map(exact.matches) == [true, false, false])
    #expect(errors.allSatisfy(ToleratedServiceError(code: 214, field: "banner").matches))
    #expect(decoded.error.partialData)
    #expect(decoded.error.decodeIssues.isEmpty)
  }

  @Test(arguments: ["true", "null", "-1", "1.5", "{}", "[]"])
  func malformedComponentsCannotBecomeAToleratedPath(component: String) async throws {
    let decoded = try await decode(
      "{\"data\":{\"items\":[]},\"errors\":[{\"code\":214,\"path\":[\"items\",\(component),\"banner\"]}]}"
    )
    let error = try #require(decoded.error.serviceErrors.first)
    #expect(!error.pathIsValid)
    #expect(error.path.isEmpty)
    #expect(decoded.error.decodeIssues.count == 1)
    #expect(!ToleratedServiceError(code: 214, field: "banner").matches(error))
    #expect(!ToleratedServiceError(code: 214, path: []).matches(error))
    #expect(decoded.error.partialData)
    #expect(decoded.data != nil)
  }

  @Test func missingPathsAreOptionalButWrongPathContainersAreMalformed() async throws {
    let decoded = try await decode(
      #"{"errors":[{"code":214},{"code":214,"path":null},{"code":214,"path":"banner"}]}"#)
    #expect(decoded.error.serviceErrors.map(\.pathIsValid) == [true, true, false])
    #expect(decoded.error.decodeIssues.count == 1)
    #expect(!decoded.error.partialData)
  }

  private func decode(_ body: String) async throws -> DecodedEnvelope {
    try await ResponseDecoder.decode(
      NetworkResponse(
        url: URL(string: "https://fixture.invalid/graphql")!, status: 200, body: Data(body.utf8)),
      mode: .anonymous, revision: nil, graphQL: true)
  }
}
