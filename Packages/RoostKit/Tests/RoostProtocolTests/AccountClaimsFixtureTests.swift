import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostProtocol

/// Synthetic `GetUserClaims` answers (`RWEB-100`): a claim with granted and ungranted resources,
/// an account without claims, and an error.
struct AccountClaimsFixtureTests {
  private func payload(_ name: String) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/RWEB-100")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    #expect(fixture.at(["provenance"])?.stringValue == "synthetic")
    #expect(fixture.at(["contractID"])?.stringValue == "RWEB-100")
    return try #require(fixture.at(["payload"]))
  }

  @Test func claimsKeepTheirProductsAndOnlyGrantedSwitches() throws {
    let data = try #require(try payload("claims-synthetic").at(["data"]))
    let claims = try ComposeAccountClaims.decode(data)
    #expect(claims.products == ["premium-basic", "synthetic-claim-without-resources"])
    #expect(claims.grants == ["subscriptions_long_video_upload"])
    let limits = ComposeCapabilities.evaluate(
      claims: claims,
      config: ComposeFeatureConfig(values: ["subscriptions_long_video_upload": .bool(true)]))
    #expect(limits.allowsLongPosts && limits.usesLongVideoEndpoint)
  }

  @Test func anAccountWithoutClaimsHasNone() throws {
    let data = try #require(try payload("no-claims-synthetic").at(["data"]))
    #expect(try ComposeAccountClaims.decode(data) == .none)
    #expect(try ComposeAccountClaims.decode(.object(["viewer_v2": .object([:])])) == .none)
  }

  @Test func answersWithoutAViewerAreNotRecognized() throws {
    let error = try payload("error-synthetic")
    #expect(throws: ComposeCapabilitiesError.claimsUnrecognized) {
      try ComposeAccountClaims.decode(error)
    }
    #expect(throws: ComposeCapabilitiesError.claimsUnrecognized) {
      try ComposeAccountClaims.decode(.object([:]))
    }
    #expect(throws: ComposeCapabilitiesError.claimsUnrecognized) {
      try ComposeAccountClaims.decode(.object(["viewer_v2": .object(["claims": .string("x")])]))
    }
  }
}
