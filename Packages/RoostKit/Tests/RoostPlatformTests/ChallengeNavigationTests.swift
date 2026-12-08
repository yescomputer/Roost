import Foundation
import RoostNetworking
import Testing

@testable import RoostPlatform

struct ChallengeNavigationTests {
  private func response(_ path: String, status: Int = 200, challenge: Bool = false)
    -> NetworkResponse
  {
    NetworkResponse(
      url: URL(string: "https://x.com" + path)!, status: status,
      headers: challenge ? ["cf-mitigated": "challenge"] : [:])
  }

  @Test func accountCheckpointWaitsForHomeAndNeverClearsOnItsSuccessfulDocument() {
    var navigation = ChallengeNavigation(page: response("/account/access").url)
    func accepts(_ response: NetworkResponse) -> Bool { navigation.accepts(response) }
    #expect(navigation.confirmsAccount)
    #expect(!accepts(response("/account/access?private=SYNTHETIC")))
    #expect(!accepts(response("/login")))
    #expect(!accepts(response("/i/flow/login")))
    #expect(!accepts(response("/")))
    #expect(!accepts(response("/home", status: 302)))
    #expect(!accepts(response("/home", status: 403)))
    #expect(!accepts(response("/home", challenge: true)))
    #expect(
      !accepts(
        NetworkResponse(url: URL(string: "https://other.invalid/home")!, status: 200)))
    #expect(accepts(response("/home")))
    // A later checkpoint is not cleared by an earlier successful Home response.
    #expect(!accepts(response("/account/access")))
  }

  @Test func browserVerificationThatLandsAtAccountAccessBecomesAccountConfirmation() {
    var navigation = ChallengeNavigation(page: response("/").url)
    func accepts(_ response: NetworkResponse) -> Bool { navigation.accepts(response) }
    #expect(!navigation.confirmsAccount)
    #expect(!accepts(response("/", challenge: true)))
    #expect(!accepts(response("/account/access")))
    #expect(navigation.confirmsAccount)
    #expect(!accepts(response("/")))
    #expect(accepts(response("/home")))
    var ordinary = ChallengeNavigation(page: response("/").url)
    func ordinaryAccepts(_ response: NetworkResponse) -> Bool { ordinary.accepts(response) }
    #expect(!ordinaryAccepts(response("/i/flow/login")))
    #expect(ordinaryAccepts(response("/")))
  }

  @Test func onlyTheExactXDocumentRouteIsAnAccountCheckpoint() {
    #expect(ChallengeDetection.xWebDocument.matches(response("/account/access")))
    #expect(!ChallengeDetection.cloudflare.matches(response("/account/access")))
    for path in ["/home", "/account/access/", "/account/%61ccess", "/i/api/account/access"] {
      #expect(!ChallengeDetection.xWebDocument.matches(response(path)))
    }
    for address in [
      "https://other.invalid/account/access", "https://x.com:8443/account/access",
      "http://x.com/account/access",
    ] {
      #expect(
        !ChallengeDetection.xWebDocument.matches(
          NetworkResponse(url: URL(string: address)!, status: 200)))
    }
    #expect(!ChallengeDetection.xWebDocument.matches(response("/account/access", status: 302)))
    #expect(ChallengeDetection.xWebDocument.matches(response("/", challenge: true)))
  }
}
