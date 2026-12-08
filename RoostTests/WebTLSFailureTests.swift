import Foundation
import RoostAppleBridges
import RoostCredentials
import RoostIdentity
import RoostNetworking
import RoostPlatform
import Testing
import UIKit
import WebKit

#if DEBUG
  @testable import RoostSynthetic
#endif

/// Loopback certificate tests run only against scripts/serve-tls-validation.py.
private let tlsTestPort: UInt16? = {
  guard let value = ProcessInfo.processInfo.environment["ROOST_TLS_TEST_PORT"],
    let port = UInt16(value), port > 0
  else { return nil }
  return port
}()

@Suite(.serialized) struct WebTLSFailureTests {
  @Test(
    .enabled(
      if: tlsTestPort != nil, "Requires scripts/serve-tls-validation.py and ROOST_TLS_TEST_PORT"))
  @MainActor
  func testLocalUntrustedCertificateStopsLoginWithoutSaving() async throws {
    let port = try #require(tlsTestPort)
    let contextID = UUID()
    let controller = WebLoginController(contextID: contextID, tlsValidationPort: port)
    var saved = false
    controller.onCandidate = { _ in saved = true }
    let window = try show(controller)
    defer {
      controller.stop()
      window.isHidden = true
      window.rootViewController = nil
    }
    try await waitForFailure { controller.state.failure == .tls }
    #expect(controller.state.phase == .failed)
    #expect(!controller.state.isLoading)
    #expect(!controller.state.canRetry)
    #expect(!saved)
    controller.retry()
    #expect(controller.state.failure == .tls)
    controller.stop()
    window.isHidden = true
    window.rootViewController = nil
    try await removeContext(contextID)
  }

  @Test(
    .enabled(
      if: tlsTestPort != nil, "Requires scripts/serve-tls-validation.py and ROOST_TLS_TEST_PORT"))
  @MainActor
  func testLocalUntrustedCertificateStopsVerificationWithoutClearance() async throws {
    let port = try #require(tlsTestPort)
    let contextID = UUID()
    let controller = try challengeController(
      contextID: contextID, page: LocalTLSValidation.url(for: .challenge, port: port))
    var cleared = false
    controller.onCleared = { _ in cleared = true }
    let window = try show(controller)
    defer {
      controller.stop()
      window.isHidden = true
      window.rootViewController = nil
    }
    try await waitForFailure { controller.state.failure == .tls }
    #expect(controller.state.phase == .failed)
    #expect(!cleared)
    controller.reload()
    #expect(controller.state.failure == .tls)
    controller.stop()
    window.isHidden = true
    window.rootViewController = nil
    try await removeContext(contextID)
  }

  @Test(
    .enabled(
      if: tlsTestPort != nil, "Requires scripts/serve-tls-validation.py and ROOST_TLS_TEST_PORT"))
  func testLocalUntrustedCertificateIsRejectedByNativeTransport() async throws {
    let port = try #require(tlsTestPort)
    let transport = try URLSessionTransport()
    let error = await #expect(
      throws: (any Error).self, "Untrusted server must not supply a response"
    ) {
      _ = try await transport.send(
        URLRequest(url: LocalTLSValidation.url(for: .login, port: port)), maximumBytes: 1024)
    }
    if let error {
      #expect(ResponseDecoder.transportFailure(error) == .tls)
    }
  }

  @MainActor private func removeContext(_ contextID: UUID) async throws {
    // WebKit releases its network process asynchronously after the last view is stopped.
    // Retry this test's exact identifier only; never enumerate or remove unrelated stores.
    for attempt in 1...5 {
      do {
        try await WKWebsiteDataStore.remove(forIdentifier: contextID)
        return
      } catch {
        if attempt == 5 { throw error }
        try await Task.sleep(for: .milliseconds(200 * attempt))
      }
    }
  }

  @MainActor private func show(_ controller: UIViewController) throws -> UIWindow {
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = controller
    window.makeKeyAndVisible()
    return window
  }

  @MainActor private func waitForFailure(_ ready: @escaping @MainActor @Sendable () -> Bool)
    async throws
  {
    try await waitForObservation(ready, timeout: .seconds(15))
    #expect(ready(), "WebKit must report a terminal certificate failure")
  }

  @Test @MainActor
  func testLoginCertificateFailureSurvivesLateWebCallbacks() {
    let controller = WebLoginController(contextID: UUID())
    let web = emptyWebView()
    controller.webView(
      web, didFailProvisionalNavigation: nil,
      withError: URLError(.serverCertificateUntrusted))
    #expect(controller.state.failure == .tls)
    controller.webView(web, didStartProvisionalNavigation: nil)
    #expect(!controller.state.isLoading)
    controller.webViewWebContentProcessDidTerminate(web)
    #expect(controller.state.failure == .tls)
    controller.webView(web, didFail: nil, withError: URLError(.networkConnectionLost))
    controller.webView(web, didFinish: nil)
    controller.retry()
    #expect(controller.state.failure == .tls)
    #expect(controller.state.phase == .failed)
    #expect(!controller.state.canRetry)
    controller.stop()
  }

  @Test @MainActor
  func testVerificationCertificateFailureSurvivesLateWebCallbacks() throws {
    let controller = try challengeController()
    let web = emptyWebView()
    controller.webView(
      web, didFailProvisionalNavigation: nil,
      withError: URLError(.serverCertificateUntrusted))
    #expect(controller.state.failure == .tls)
    controller.webViewWebContentProcessDidTerminate(web)
    #expect(controller.state.failure == .tls)
    controller.webView(web, didFail: nil, withError: URLError(.networkConnectionLost))
    controller.webView(web, didFinish: nil)
    controller.reload()
    #expect(controller.state.failure == .tls)
    #expect(controller.state.phase == .failed)
    controller.stop()
  }

  @Test @MainActor
  func testClientCertificateRequiredIsAlsoATerminalTrustFailure() throws {
    let web = emptyWebView()
    let login = WebLoginController(contextID: UUID())
    let verification = try challengeController()
    login.webView(web, didFail: nil, withError: URLError(.clientCertificateRequired))
    verification.webView(web, didFail: nil, withError: URLError(.clientCertificateRequired))
    #expect(login.state.failure == .tls)
    #expect(verification.state.failure == .tls)
    login.stop()
    verification.stop()
  }

  @MainActor private func emptyWebView() -> WKWebView {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    return WKWebView(frame: .zero, configuration: configuration)
  }

  @MainActor private func challengeController(
    contextID: UUID = UUID(), page: URL = URL(string: "https://fixture.invalid/")!
  ) throws -> ChallengeWebController {
    ChallengeWebController(
      contextID: contextID, page: page,
      profile: try BrowserProfile(
        userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime))
  }
}
