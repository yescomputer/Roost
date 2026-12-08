public import Foundation

public enum WebTimelineSnifferPreset: String, CaseIterable, Sendable, Identifiable {
  case home
  case explore
  case lists
  case communities
  case bookmarks

  public var id: String { rawValue }

  public var url: URL {
    var parts = URLComponents()
    parts.scheme = "https"
    parts.host = "x.com"
    switch self {
    case .home: parts.path = "/home"
    case .explore: parts.path = "/explore"
    case .lists: parts.path = "/i/lists"
    case .communities: parts.path = "/i/communities/suggested"
    case .bookmarks: parts.path = "/i/bookmarks"
    }
    return parts.url!
  }
}

#if canImport(UIKit)
  public import Observation
  public import RoostDomain
  public import RoostIdentity
  import RoostNetworking
  public import UIKit
  public import WebKit

  @MainActor @Observable
  public final class WebTimelineSnifferState {
    public fileprivate(set) var loading = true
    public fileprivate(set) var failure: WebNavigationFailure?
    public fileprivate(set) var currentHost = "x.com"
    public fileprivate(set) var candidates: [SniffedTimelineCandidate] = []
    public fileprivate(set) var rejectedCount = 0

    public init() {}

    public func recordCandidate(method: String, url: URL) {
      guard
        let candidate = try? CustomTimelineSourceValidator.parseCandidate(
          method: method, url: url)
      else {
        if url.path.hasPrefix("/i/api/graphql/") {
          rejectedCount += 1
        }
        return
      }
      if let index = candidates.firstIndex(where: { $0.fingerprint == candidate.fingerprint }) {
        candidates.remove(at: index)
      }
      candidates.insert(candidate, at: 0)
      if candidates.count > 40 {
        candidates.removeLast(candidates.count - 40)
      }
    }

    public func clearCandidates() {
      candidates.removeAll()
      rejectedCount = 0
    }
  }

  @MainActor
  private final class TimelineSnifferScriptProxy: NSObject, WKScriptMessageHandler {
    weak var owner: WebTimelineSnifferController?

    init(owner: WebTimelineSnifferController) {
      self.owner = owner
    }

    func userContentController(
      _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
    ) {
      owner?.handleScriptMessage(message)
    }
  }

  /// Account-isolated `https://x.com` browser surface that observes outgoing GraphQL GET URLs
  /// (never cookies, headers, tokens, or request/response bodies) and converts read-only
  /// queries into sanitized `SniffedTimelineCandidate` values.
  @MainActor
  public final class WebTimelineSnifferController: UIViewController, WKNavigationDelegate {
    private static let handlerName = "roostTimelineSniffer"
    public static let maximumObservedURLUTF8Bytes = 32_768

    private static let observerScript = """
      (() => {
        if (window.__roostTimelineSnifferInstalled) return;
        window.__roostTimelineSnifferInstalled = true;
        if (location.protocol !== 'https:' || location.hostname !== 'x.com') return;
        const post = (method, rawURL) => {
          try {
            if (typeof rawURL !== 'string' || rawURL.length === 0 || rawURL.length > 32768) return;
            const resolved = new URL(rawURL, location.origin);
            if (resolved.origin !== 'https://x.com') return;
            if (!resolved.pathname.startsWith('/i/api/graphql/')) return;
            const bridge = window.webkit && window.webkit.messageHandlers
              && window.webkit.messageHandlers.roostTimelineSniffer;
            if (bridge) {
              bridge.postMessage({
                method: String(method || 'GET').toUpperCase(),
                url: resolved.href
              });
            }
          } catch (_) {}
        };
        const originalFetch = window.fetch;
        if (typeof originalFetch === 'function') {
          window.fetch = function(input, init) {
            try {
              const rawURL = typeof input === 'string'
                ? input
                : (input && typeof input.url === 'string' ? input.url : '');
              const method = (init && init.method)
                || (input && typeof input === 'object' && input.method)
                || 'GET';
              post(method, rawURL);
            } catch (_) {}
            return originalFetch.apply(this, arguments);
          };
        }
        const originalOpen = XMLHttpRequest.prototype.open;
        if (typeof originalOpen === 'function') {
          XMLHttpRequest.prototype.open = function(method, url) {
            try {
              post(method, typeof url === 'string' ? url : String(url || ''));
            } catch (_) {}
            return originalOpen.apply(this, arguments);
          };
        }
      })();
      """

    public let state = WebTimelineSnifferState()
    private let contextID: UUID
    private let profile: BrowserProfile
    private let validate: @MainActor () async -> Bool
    private var currentURL: URL
    private var active = true
    private var webView: WKWebView?

    public init(
      initialPreset: WebTimelineSnifferPreset = .home,
      contextID: UUID,
      profile: BrowserProfile,
      validate: @escaping @MainActor () async -> Bool
    ) {
      self.currentURL = initialPreset.url
      self.contextID = contextID
      self.profile = profile
      self.validate = validate
      super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    public override func viewDidLoad() {
      super.viewDidLoad()
      guard active else { return }
      view.backgroundColor = .systemBackground
      let configuration = WKWebViewConfiguration()
      configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: contextID)
      let contentController = WKUserContentController()
      contentController.add(
        TimelineSnifferScriptProxy(owner: self), name: Self.handlerName)
      contentController.addUserScript(
        WKUserScript(
          source: Self.observerScript,
          injectionTime: .atDocumentStart,
          forMainFrameOnly: true))
      configuration.userContentController = contentController
      let web = WKWebView(frame: .zero, configuration: configuration)
      web.customUserAgent = profile.userAgent
      web.navigationDelegate = self
      web.allowsBackForwardNavigationGestures = true
      #if DEBUG
        web.isInspectable = true
      #endif
      web.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(web)
      NSLayoutConstraint.activate([
        web.topAnchor.constraint(equalTo: view.topAnchor),
        web.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        web.leadingAnchor.constraint(equalTo: view.leadingAnchor),
        web.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      ])
      webView = web
      load(currentURL)
    }

    public func open(_ preset: WebTimelineSnifferPreset) {
      load(preset.url)
    }

    public func reload() {
      guard active, let webView else { return }
      state.failure = nil
      state.loading = true
      load(webView.url ?? currentURL)
    }

    private func load(_ url: URL) {
      guard active, Self.allowsMainFrame(url) else { return }
      currentURL = url
      state.currentHost = url.host ?? "x.com"
      guard let webView else { return }
      state.failure = nil
      state.loading = true
      var request = URLRequest(url: url)
      request.setValue(profile.acceptLanguage, forHTTPHeaderField: "Accept-Language")
      webView.load(request)
    }

    public func stop() {
      guard active else { return }
      active = false
      if let webView {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(
          forName: Self.handlerName)
        webView.configuration.userContentController.removeAllUserScripts()
        webView.removeFromSuperview()
      }
      webView = nil
    }

    /// The account session ended: the page is closed and shows its failure.
    private func invalidate() {
      guard active else { return }
      state.failure = .connection
      state.loading = false
      stop()
    }

    fileprivate func handleScriptMessage(_ message: WKScriptMessage) {
      guard active, message.name == Self.handlerName,
        message.frameInfo.isMainFrame,
        message.frameInfo.securityOrigin.protocol.lowercased() == "https",
        message.frameInfo.securityOrigin.host.lowercased() == "x.com",
        let body = message.body as? [String: Any],
        let method = body["method"] as? String,
        let rawURL = body["url"] as? String,
        rawURL.utf8.count <= Self.maximumObservedURLUTF8Bytes,
        let url = URL(string: rawURL)
      else { return }
      // The page's session was checked when it was navigated to; each request it makes is
      // only a candidate, validated again when one is chosen.
      state.recordCandidate(method: method, url: url)
    }

    public nonisolated static func allowsMainFrame(_ url: URL) -> Bool {
      guard url.scheme?.lowercased() == "https",
        url.user == nil, url.password == nil,
        let origin = try? NetworkOrigin(url),
        origin.scheme == "https", origin.port == 443
      else { return false }
      return ["x.com", "twitter.com"].contains { host in
        origin.host == host || origin.host.hasSuffix("." + host)
      }
    }

    public func webView(
      _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
      decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
      guard active, let url = action.request.url, action.targetFrame != nil else {
        decisionHandler(.cancel)
        return
      }
      let mainFrame = action.targetFrame?.isMainFrame == true
      let allowed: Bool
      if url.absoluteString == "about:blank" || url.absoluteString == "about:srcdoc" {
        allowed = !mainFrame
      } else if mainFrame {
        allowed = Self.allowsMainFrame(url)
      } else {
        allowed = url.scheme?.lowercased() == "https" && url.user == nil && url.password == nil
      }
      guard allowed else {
        decisionHandler(.cancel)
        return
      }
      // The session is checked for the page itself; its frames load within it.
      guard mainFrame else {
        decisionHandler(.allow)
        return
      }
      Task { [weak self] in
        guard let self, self.active else {
          decisionHandler(.cancel)
          return
        }
        guard await self.validate() else {
          decisionHandler(.cancel)
          self.invalidate()
          return
        }
        decisionHandler(self.active ? .allow : .cancel)
      }
    }

    public func webView(
      _ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
      decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
    ) {
      guard active else {
        decisionHandler(.cancel)
        return
      }
      if response.isForMainFrame {
        guard let http = response.response as? HTTPURLResponse,
          let url = http.url, Self.allowsMainFrame(url),
          (200..<400).contains(http.statusCode)
        else {
          state.failure = .connection
          state.loading = false
          decisionHandler(.cancel)
          return
        }
        state.currentHost = url.host ?? "x.com"
      }
      decisionHandler(.allow)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
      guard active else { return }
      state.loading = false
    }

    public func webView(
      _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
      withError error: any Error
    ) {
      guard active else { return }
      let kind = WebNavigationFailure.classify(error)
      guard kind != .ignore else { return }
      state.failure = kind
      state.loading = false
    }

    public func webView(
      _ webView: WKWebView, didFail navigation: WKNavigation!,
      withError error: any Error
    ) {
      self.webView(webView, didFailProvisionalNavigation: navigation, withError: error)
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
      guard active else { return }
      state.failure = .connection
      state.loading = false
    }
  }
#endif
