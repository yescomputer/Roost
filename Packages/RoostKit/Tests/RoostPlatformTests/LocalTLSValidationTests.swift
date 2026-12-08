import Foundation
import RoostPlatform
import Testing

@testable import RoostSynthetic

struct LocalTLSValidationTests {
  private let base = ["--roost-ui-test", UUID().uuidString, "--roost-synthetic-timelines"]

  @Test(arguments: [LocalTLSValidation.Page.login, .challenge])
  func onlyExplicitSyntheticNamespacesCanSelectLoopbackTLS(_ page: LocalTLSValidation.Page) {
    let option = ["--roost-tls-" + page.rawValue, "8443"]
    #expect(LocalTLSValidation.port(for: page, arguments: base + option) == 8443)
    #expect(LocalTLSValidation.port(for: page, arguments: option) == nil)
    #expect(
      LocalTLSValidation.port(
        for: page,
        arguments: ["--roost-ui-test", "invalid", "--roost-synthetic-timelines"] + option) == nil)
    #expect(LocalTLSValidation.port(for: page, arguments: Array(base.prefix(2)) + option) == nil)
    #expect(LocalTLSValidation.port(for: page, arguments: base + option + option) == nil)
    let url = LocalTLSValidation.url(for: page, port: 8443)
    #expect(url.scheme == "https")
    #expect(url.host == "127.0.0.1")
    #expect(url.port == 8443)
    #expect(url.path == "/" + page.rawValue)
  }

  @Test(arguments: ["0", "-1", "65536", "", "https://x.com", "8443@x.com", "8443/path"])
  func portCannotInjectAnAddressOrDisableTheGate(_ value: String) {
    #expect(
      LocalTLSValidation.port(for: .login, arguments: base + ["--roost-tls-login", value]) == nil)
  }

  @Test func missingOrOtherPagePortCannotSelectLoginTLS() {
    #expect(LocalTLSValidation.port(for: .login, arguments: base + ["--roost-tls-login"]) == nil)
    #expect(
      LocalTLSValidation.port(for: .login, arguments: base + ["--roost-tls-challenge", "8443"])
        == nil)
  }
}
