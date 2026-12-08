#if canImport(UIKit)
  import RoostPlatform
  public import Foundation
  public import Observation
  public import RoostCredentials
  public import RoostIdentity
  public import RoostNetworking
  public import UIKit
  public import WebKit

  public enum ChallengePagePhase: Sendable, Equatable {
    case loading, verifying, saving, failed
  }
  public enum ChallengePageFailure: Sendable, Equatable {
    case connection, tls, webProcess, unsupportedNavigation
  }

  @MainActor @Observable
  public final class ChallengePageState {
    public var phase: ChallengePagePhase = .loading
    public var failure: ChallengePageFailure?
    public var host: String
    public var confirmsAccount: Bool
    public var canRetry = false
    init(host: String, confirmsAccount: Bool) {
      self.host = host
      self.confirmsAccount = confirmsAccount
    }
  }

  /// Presents an interactive verification page in the account's isolated WebKit context using its
  /// captured login user agent so clearance cookies match native requests. Account checkpoints
  /// wait for a same-origin Home response rather than treating an HTTP 200 checkpoint document as
  /// cleared; business logic never automates verification or imports `auth_token`/`ct0` from a
  /// challenge page back into the native cookie jar.
  @MainActor
  public final class ChallengeWebController: UIViewController, WKNavigationDelegate,
    WKHTTPCookieStoreObserver
  {
    public let state: ChallengePageState
    public var onCleared: (@MainActor ([CookieRecord]) -> Void)?
    private let contextID: UUID
    private let page: URL
    private let profile: BrowserProfile
    private var navigation: ChallengeNavigation
    private let navigationPolicy: WebAuthenticationNavigation
    private var webView: WKWebView?
    private var cleared = false
    private var shownPage = false
    private var active = true
    private var cookieStore: WKHTTPCookieStore?
    private var cookieCapture: ChallengeCookieCapture?
    private var currentNavigation: WKNavigation?

    public init(
      contextID: UUID, page: URL, profile: BrowserProfile,
      detection: ChallengeDetection = .cloudflare
    ) {
      self.contextID = contextID
      self.page = page
      self.profile = profile
      navigation = ChallengeNavigation(page: page, detection: detection)
      navigationPolicy = WebAuthenticationNavigation(challenge: page)
      state = ChallengePageState(host: page.host ?? "", confirmsAccount: navigation.confirmsAccount)
      super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    public override func viewDidLoad() {
      super.viewDidLoad()
      guard active else { return }
      view.backgroundColor = .systemBackground
      let configuration = WKWebViewConfiguration()
      configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: contextID)
      let webView = WKWebView(frame: .zero, configuration: configuration)
      webView.customUserAgent = profile.userAgent
      webView.navigationDelegate = self
      #if DEBUG
        webView.isInspectable = true
      #endif
      webView.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(webView)
      NSLayoutConstraint.activate([
        webView.topAnchor.constraint(equalTo: view.topAnchor),
        webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
        webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      ])
      self.webView = webView
      let store = configuration.websiteDataStore.httpCookieStore
      cookieStore = store
      cookieCapture = ChallengeCookieCapture(
        page: page,
        readCookies: { await store.allCookies().compactMap { try? CookieRecord($0) } },
        complete: { [weak self] cookies in
          guard let self, self.active else { return }
          self.state.phase = .saving
          self.state.canRetry = false
          self.onCleared?(cookies)
        })
      store.add(self)
      reload()
    }

    public func reload() {
      guard active, let webView, state.phase != .saving else { return }
      cookieCapture?.reset()
      cleared = false
      shownPage = false
      currentNavigation = nil
      webView.stopLoading()
      state.phase = .loading
      state.failure = nil
      state.canRetry = true
      var request = URLRequest(url: page)
      request.setValue(profile.acceptLanguage, forHTTPHeaderField: "Accept-Language")
      currentNavigation = webView.load(request)
    }

    public func stop() {
      active = false
      shownPage = false
      cookieCapture?.reset()
      cookieCapture = nil
      cookieStore?.remove(self)
      cookieStore = nil
      currentNavigation = nil
      state.canRetry = false
      onCleared = nil
      if let webView {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.removeFromSuperview()
      }
      webView = nil
      if isViewLoaded { view = UIView() }
    }

    public func webView(
      _ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!
    ) {
      guard active, state.phase != .saving else { return }
      currentNavigation = navigation
      cookieCapture?.reset()
      cleared = false
      state.phase = .loading
      state.failure = nil
      state.canRetry = true
    }

    public func webView(
      _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
      decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
      guard active, state.phase != .saving, let url = navigationAction.request.url else {
        decisionHandler(.cancel)
        return
      }
      // New-window links (e.g. target="_blank" privacy/terms links) cannot open here and must not
      // reset clearance or fail an otherwise valid challenge page.
      guard let targetFrame = navigationAction.targetFrame else {
        decisionHandler(.cancel)
        return
      }
      let isMainFrame = targetFrame.isMainFrame
      guard navigationPolicy.allows(url, mainFrame: isMainFrame) else {
        if isMainFrame, WebAuthenticationNavigation.reportsRejection(url, shownPage: shownPage) {
          cookieCapture?.reset()
          cleared = false
          state.phase = .failed
          state.failure = .unsupportedNavigation
        }
        decisionHandler(.cancel)
        return
      }
      if isMainFrame {
        cookieCapture?.reset()
        cleared = false
      }
      decisionHandler(.allow)
    }

    public func webView(
      _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
      decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
    ) {
      guard active, state.phase != .saving, let responseURL = navigationResponse.response.url,
        navigationPolicy.allows(responseURL, mainFrame: navigationResponse.isForMainFrame)
      else {
        if active, state.phase != .saving, navigationResponse.isForMainFrame {
          cookieCapture?.reset()
          cleared = false
          state.phase = .failed
          state.failure = .unsupportedNavigation
        }
        decisionHandler(.cancel)
        return
      }
      if navigationResponse.isForMainFrame,
        let http = navigationResponse.response as? HTTPURLResponse,
        let url = http.url
      {
        state.host = url.host ?? state.host
        let response = NetworkResponse(
          url: url, status: http.statusCode,
          headers: http.allHeaderFields.reduce(into: [:]) { result, field in
            if let name = field.key as? String, let value = field.value as? String {
              result[name] = value
            }
          })
        cleared = navigation.accepts(response)
        state.confirmsAccount = navigation.confirmsAccount
        if !cleared { state.phase = .verifying }
      }
      decisionHandler(.allow)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
      guard active, state.phase != .saving, navigation === currentNavigation else { return }
      shownPage = true
      guard cleared else {
        if state.phase == .loading { state.phase = .verifying }
        return
      }
      state.phase = .verifying
      cookieCapture?.begin(allowsEmpty: self.navigation.confirmsAccount)
    }

    public nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
      Task { @MainActor [weak self] in
        self?.cookieCapture?.cookiesDidChange()
      }
    }

    public func webView(
      _ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
      completionHandler:
        @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
      completionHandler(active ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }

    public func webView(
      _ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error
    ) { if navigation === currentNavigation { navigationFailed(error) } }
    public func webView(
      _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
      withError error: any Error
    ) { if navigation === currentNavigation { navigationFailed(error) } }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
      guard active, state.phase != .saving else { return }
      cookieCapture?.reset()
      cleared = false
      state.phase = .failed
      state.failure = .webProcess
    }

    private func navigationFailed(_ error: any Error) {
      guard active, state.phase != .saving else { return }
      let failure = WebNavigationFailure.classify(error)
      guard failure != .ignore else { return }
      cookieCapture?.reset()
      cleared = false
      state.phase = .failed
      state.failure = failure == .tls ? .tls : .connection
      if state.failure == .tls { stop() }
    }
  }
#endif
