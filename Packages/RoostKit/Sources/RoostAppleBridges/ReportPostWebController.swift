#if canImport(UIKit)
  public import Foundation
  public import Observation
  public import RoostDomain
  public import RoostIdentity
  public import UIKit
  public import WebKit

  @MainActor @Observable public final class ReportPostPageState {
    public fileprivate(set) var loading = true
    public fileprivate(set) var failed = false
  }
  /// X owns the form and any submission confirmation. This controller neither reads its form
  /// data nor interprets a document HTTP 200 as a completed report.
  @MainActor public final class ReportPostWebController: UIViewController, WKNavigationDelegate {
    public let state = ReportPostPageState()
    private let page: PostReportPage
    private let contextID: UUID
    private let profile: BrowserProfile
    private let validate: @MainActor () async -> Bool
    private var active = true
    private var webView: WKWebView?
    public init(
      page: PostReportPage, contextID: UUID, profile: BrowserProfile,
      validate: @escaping @MainActor () async -> Bool
    ) {
      self.page = page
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
      let web = WKWebView(frame: .zero, configuration: configuration)
      web.customUserAgent = profile.userAgent
      web.navigationDelegate = self
      web.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(web)
      NSLayoutConstraint.activate([
        web.topAnchor.constraint(equalTo: view.topAnchor),
        web.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        web.leadingAnchor.constraint(equalTo: view.leadingAnchor),
        web.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      ])
      webView = web
      var request = URLRequest(url: page.url)
      request.setValue(profile.acceptLanguage, forHTTPHeaderField: "Accept-Language")
      web.load(request)
    }
    public func stop() {
      active = false
      webView?.stopLoading()
      webView?.navigationDelegate = nil
      webView?.removeFromSuperview()
      webView = nil
    }
    /// The account session ended: the page is closed and says it could not be loaded.
    private func invalidate() {
      guard active else { return }
      state.failed = true
      state.loading = false
      stop()
    }
    public func webView(
      _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
      decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
      guard active, let url = action.request.url, let frame = action.targetFrame,
        url.absoluteString == "about:blank" || PostReportPage.allows(url, post: page.target.post)
      else {
        decisionHandler(.cancel)
        return
      }
      // The session is checked for the page itself; its frames load within it.
      guard frame.isMainFrame else {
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
          let url = http.url, PostReportPage.allows(url, post: page.target.post),
          (200..<300).contains(http.statusCode)
        else {
          state.failed = true
          state.loading = false
          decisionHandler(.cancel)
          return
        }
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
      guard active, WebNavigationFailure.classify(error) != .ignore else { return }
      state.failed = true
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
      state.failed = true
      state.loading = false
    }
  }
#endif
