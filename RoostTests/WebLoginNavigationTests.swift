import Foundation
import Observation
import RoostAppleBridges
import RoostIdentity
import Testing
import WebKit

@Suite(.serialized) struct WebLoginNavigationTests {
  @Test @MainActor
  func test_NET_18_inlineChallengeFramesRenderWithBothNavigationDelegates() async throws {
    for isChallenge in [false, true] {
      let profile = try BrowserProfile(
        userAgent: "SYNTHETIC-BROWSER", acceptLanguage: "en", source: .runtime, capturedAt: Date())
      let probe = InlineChallengeProbe(isChallenge: isChallenge, profile: profile)
      let configuration = WKWebViewConfiguration()
      configuration.websiteDataStore = .nonPersistent()
      configuration.userContentController.add(probe, name: "syntheticReady")
      let webView = WKWebView(frame: .zero, configuration: configuration)
      webView.navigationDelegate = probe
      defer {
        webView.stopLoading()
        webView.navigationDelegate = nil
        configuration.userContentController.removeScriptMessageHandler(forName: "syntheticReady")
        probe.login.stop()
        probe.challenge.stop()
      }
      // All content is local. The base URL supplies an origin without sending a request to X.
      webView.loadHTMLString(
        """
        <!doctype html><html><body><iframe srcdoc="&lt;script&gt;
        window.webkit.messageHandlers.syntheticReady.postMessage('SYNTHETIC');
        &lt;/script&gt;"></iframe></body></html>
        """, baseURL: URL(string: "https://x.com/"))
      try await waitForObservation({ probe.rendered }, timeout: .seconds(15))
      #expect(probe.allowedSrcdoc)
      #expect(probe.login.state.failure == nil)
      #expect(probe.challenge.state.failure == nil)
    }
  }

  @Test @MainActor
  func initialOpaqueFrameAllowsLoginWithoutTrustingItsOrigin() async throws {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    let webView = WKWebView(frame: .zero, configuration: configuration)
    let probe = InitialLoginNavigationProbe()
    webView.navigationDelegate = probe
    defer {
      webView.stopLoading()
      webView.navigationDelegate = nil
      probe.controller.stop()
    }
    let login = try #require(URL(string: "https://x.com/i/flow/login"))
    webView.load(URLRequest(url: login))
    try await waitForObservation({ probe.policy != nil }, timeout: .seconds(15))
    #expect(probe.sourceScheme == "")
    #expect(probe.sourceHost == "")
    #expect(probe.sourcePort == 0)
    #expect(probe.policy == .allow)
    #expect(probe.controller.state.failure == nil)
    #expect(!probe.controller.isViewLoaded)
  }

  @MainActor @Observable
  fileprivate final class InitialLoginNavigationProbe: NSObject, WKNavigationDelegate {
    let controller = WebLoginController(contextID: UUID())
    var sourceScheme: String?
    var sourceHost: String?
    var sourcePort: Int?
    var policy: WKNavigationActionPolicy?

    func webView(
      _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
      decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
      let origin = navigationAction.sourceFrame.securityOrigin
      sourceScheme = origin.protocol
      sourceHost = origin.host
      sourcePort = origin.port
      controller.webView(webView, decidePolicyFor: navigationAction) { [self] proposed in
        // Exercise the production delegate with a real initial frame, then cancel before
        // WebKit loads the destination. This test never sends the login request to X.
        policy = proposed
        decisionHandler(.cancel)
      }
    }
  }

  @MainActor @Observable
  fileprivate final class InlineChallengeProbe: NSObject, WKNavigationDelegate,
    WKScriptMessageHandler
  {
    let login = WebLoginController(contextID: UUID())
    let challenge: ChallengeWebController
    let isChallenge: Bool
    var allowedSrcdoc = false
    var rendered = false

    init(isChallenge: Bool, profile: BrowserProfile) {
      self.isChallenge = isChallenge
      challenge = ChallengeWebController(
        contextID: UUID(), page: URL(string: "https://x.com/")!, profile: profile)
    }

    func userContentController(
      _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
    ) {
      rendered = !message.frameInfo.isMainFrame && message.body as? String == "SYNTHETIC"
    }

    func webView(
      _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
      decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
      guard navigationAction.targetFrame?.isMainFrame == false else {
        decisionHandler(.allow)
        return
      }
      let isSrcdoc = navigationAction.request.url?.absoluteString == "about:srcdoc"
      let receive: @MainActor @Sendable (WKNavigationActionPolicy) -> Void = { [self] policy in
        if isSrcdoc { allowedSrcdoc = policy == .allow }
        decisionHandler(policy)
      }
      if isChallenge {
        challenge.webView(webView, decidePolicyFor: navigationAction, decisionHandler: receive)
      } else {
        login.webView(webView, decidePolicyFor: navigationAction, decisionHandler: receive)
      }
    }

    func webView(
      _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
      decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
    ) {
      guard !navigationResponse.isForMainFrame else {
        decisionHandler(.allow)
        return
      }
      if isChallenge {
        challenge.webView(
          webView, decidePolicyFor: navigationResponse, decisionHandler: decisionHandler)
      } else {
        login.webView(
          webView, decidePolicyFor: navigationResponse, decisionHandler: decisionHandler)
      }
    }
  }
}
