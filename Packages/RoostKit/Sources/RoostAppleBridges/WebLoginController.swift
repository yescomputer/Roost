#if canImport(UIKit)
  public import RoostPlatform
  public import Foundation
  public import Observation
  public import RoostCredentials
  public import UIKit
  public import WebKit
  import RoostIdentity

  public enum WebLoginFailure: Sendable {
    case connection, tls, identityUnavailable, webProcess, unsupportedNavigation
  }
  public enum WebLoginNotice: Sendable, Equatable {
    case passkeyUnavailable
  }
  public enum WebLoginPhase: Sendable, Equatable {
    case preparing, browsing, saving, completed, failed
  }

  @MainActor @Observable
  public final class WebLoginViewState {
    public var phase: WebLoginPhase = .preparing
    public var host = "x.com"
    public var isLoading = false
    public var isLanding = false
    public var notice: WebLoginNotice?
    public var failure: WebLoginFailure?
    public var canRetry = false
    /// The document arrived but shows no field to fill in yet: its scripts are still loading.
    public var isRendering = false
    /// It has shown none for a while; the reader is told that reloading may help.
    public var isStalled = false
    public init() {}
  }

  @MainActor
  public final class WebLoginController: UIViewController, WKNavigationDelegate, WKUIDelegate,
    WKHTTPCookieStoreObserver, UIAdaptivePresentationControllerDelegate
  {
    public let state = WebLoginViewState()
    public var onCandidate: (@MainActor (WebLoginCandidate) -> Void)?
    private let contextID: UUID
    private let profiles: BrowserProfileCache
    private var rootWebView: WKWebView?
    private var urlObservation: NSKeyValueObservation?
    private var popups: [WKWebView] = []
    private var popupControllers: [UIViewController] = []
    private var pendingDialogAlert: UIAlertController?
    private var pendingDialogCancel: (@MainActor () -> Void)?
    private var cookieStore: WKHTTPCookieStore?
    private var profile: BrowserProfile?
    private var startup: Task<Void, Never>?
    private var capture: Task<Void, Never>?
    private var formWait: Task<Void, Never>?
    /// How long a loaded document may show no field before the page is called stalled.
    nonisolated static let stallDelay: Duration = .seconds(10)
    private var active = true
    private var navigationStamp = UUID()
    private var cookieStamp = UUID()
    private var lastDocumentURL: URL?
    private var shownPage = false
    private var navigationPolicy = WebAuthenticationNavigation()
    #if DEBUG
      private var tlsValidationPort: UInt16?

      public convenience init(contextID: UUID, tlsValidationPort: UInt16) {
        self.init(contextID: contextID)
        self.tlsValidationPort = tlsValidationPort
        navigationPolicy = WebAuthenticationNavigation(loginValidationPort: tlsValidationPort)
        state.host = "127.0.0.1"
      }

      private func configureWebViewInspection(_ webView: WKWebView) {
        webView.isInspectable = true
      }

      private func initialLoginURL() -> URL {
        if let tlsValidationPort {
          return WebLoginValidationEndpoint.url(port: tlsValidationPort)
        }
        return URL(string: "https://x.com/i/flow/login")!
      }
    #else
      private func configureWebViewInspection(_ webView: WKWebView) {}

      private func initialLoginURL() -> URL {
        URL(string: "https://x.com/i/flow/login")!
      }
    #endif

    public init(contextID: UUID, profiles: BrowserProfileCache = BrowserProfileCache()) {
      self.contextID = contextID
      self.profiles = profiles
      super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    public override func viewDidLoad() {
      super.viewDidLoad()
      guard active else { return }
      view.backgroundColor = .systemBackground
      let configuration = Self.configuration(contextID: contextID)
      let feedbackProxy = WebLoginFeedbackProxy(owner: self)
      configuration.userContentController.add(
        feedbackProxy, name: WebLoginScripts.feedbackHandlerName)
      WebLoginScripts.install(
        on: configuration.userContentController, includeLandingGuard: true)
      let webView = WKWebView(frame: .zero, configuration: configuration)
      webView.navigationDelegate = self
      webView.uiDelegate = self
      // Past the page's ends the sheet's own colour shows, not white in the dark appearances.
      webView.underPageBackgroundColor = .systemBackground
      configureWebViewInspection(webView)
      webView.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(webView)
      NSLayoutConstraint.activate([
        webView.topAnchor.constraint(equalTo: view.topAnchor),
        webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
        webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      ])
      rootWebView = webView
      urlObservation = webView.observe(\.url, options: [.new]) { [weak self] webView, _ in
        Task { @MainActor [weak self, weak webView] in
          guard let self, self.active, let webView, webView === self.rootWebView,
            let url = webView.url, url != self.lastDocumentURL
          else { return }
          self.lastDocumentURL = url
          self.navigationStamp = UUID()
          self.state.host = url.host ?? self.state.host
          self.scheduleCapture()
        }
      }
      cookieStore = configuration.websiteDataStore.httpCookieStore
      cookieStore?.add(self)
      start()
    }

    private func start() {
      startup?.cancel()
      startup = Task { [weak self] in await self?.prepareAndLoad() }
    }

    /// The isolated login configuration. Its user agent takes Safari's mobile form (see
    /// `SafariUserAgent`); mobile content keeps that form on iPad too, so one account keeps one
    /// agent.
    public static func configuration(
      contextID: UUID, systemVersion: String = UIDevice.current.systemVersion
    ) -> WKWebViewConfiguration {
      let configuration = WKWebViewConfiguration()
      configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: contextID)
      configuration.applicationNameForUserAgent = SafariUserAgent.applicationName(
        systemVersion: systemVersion)
      configuration.defaultWebpagePreferences.preferredContentMode = .mobile
      return configuration
    }

    private func prepareAndLoad() async {
      do {
        let language = Locale.preferredLanguages.prefix(3).joined(separator: ",")
        let resolution = try await profiles.profile(contextID: contextID, acceptLanguage: language)
        { [weak self] in
          guard let webView = self?.rootWebView else { throw AccountServiceError.notReady }
          return try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript("navigator.userAgent") { result, error in
              if let error {
                continuation.resume(throwing: error)
              } else if let value = result as? String {
                continuation.resume(returning: value)
              } else {
                continuation.resume(throwing: BrowserProfileError.invalidHeader)
              }
            }
          }
        }
        guard active, !Task.isCancelled, let webView = rootWebView else { return }
        profile = resolution.profile
        webView.customUserAgent = resolution.profile.userAgent
        retry()
      } catch { if active { fail(.connection) } }
    }

    public func retry() {
      guard active, let webView = rootWebView else { return }
      let url = initialLoginURL()
      state.failure = nil
      state.notice = nil
      state.isLanding = false
      state.phase = .browsing
      state.canRetry = false
      stopWaitingForForm()
      guard let profile else {
        // Preparing the page itself failed, so there is nothing to load again yet.
        state.isLoading = true
        start()
        return
      }
      var request = URLRequest(url: url)
      request.setValue(profile.acceptLanguage, forHTTPHeaderField: "Accept-Language")
      webView.load(request)
    }

    /// The document's scripts draw X's form after it has loaded. Until a field is there the page
    /// still counts as loading, and after `stallDelay` as stalled. Only whether a field exists is
    /// asked, never what it holds.
    private func waitForForm(in webView: WKWebView) {
      stopWaitingForForm()
      state.isRendering = true
      formWait = Task { [weak self, weak webView] in
        let began = ContinuousClock.now
        while !Task.isCancelled {
          guard let self, self.active, let webView, webView === self.rootWebView else { return }
          let shown = await Self.showsForm(webView)
          guard !Task.isCancelled else { return }
          if shown {
            self.stopWaitingForForm()
            return
          }
          if ContinuousClock.now - began >= Self.stallDelay {
            self.state.isRendering = false
            self.state.isStalled = true
          }
          do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
        }
      }
    }

    static func showsForm(_ webView: WKWebView) async -> Bool {
      let shown = try? await webView.callAsyncJavaScript(
        "return document.querySelector('input:not([type=hidden])') !== null",
        contentWorld: .defaultClient)
      return shown as? Bool == true
    }

    private func stopWaitingForForm() {
      formWait?.cancel()
      formWait = nil
      state.isRendering = false
      state.isStalled = false
    }

    public func stop() {
      active = false
      onCandidate = nil
      startup?.cancel()
      capture?.cancel()
      startup = nil
      capture = nil
      stopWaitingForForm()
      releaseViews()
    }

    private func releaseViews() {
      finishPendingDialog()
      urlObservation?.invalidate()
      urlObservation = nil
      cookieStore?.remove(self)
      cookieStore = nil
      for webView in popups + (rootWebView.map { [$0] } ?? []) {
        webView.configuration.userContentController.removeScriptMessageHandler(
          forName: WebLoginScripts.feedbackHandlerName)
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
      }
      for controller in popupControllers {
        controller.view = UIView()
        controller.navigationController?.presentationController?.delegate = nil
        controller.dismiss(animated: false)
      }
      popupControllers.removeAll()
      popups.removeAll()
      rootWebView = nil
      if isViewLoaded { view = UIView() }
    }

    private func finishPendingDialog() {
      let cancel = pendingDialogCancel
      let alert = pendingDialogAlert
      pendingDialogCancel = nil
      pendingDialogAlert = nil
      cancel?()
      alert?.dismiss(animated: false)
    }

    private func fail(_ reason: WebLoginFailure) {
      if reason == .tls { stop() }
      state.phase = .failed
      state.failure = reason
      // A certificate failure is terminal: the page is never shown or submitted.
      state.canRetry = rootWebView != nil && reason != .tls
      state.isLoading = false
      stopWaitingForForm()
    }

    public nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
      Task { @MainActor [weak self] in
        self?.cookieStamp = UUID()
        self?.scheduleCapture()
      }
    }

    private func scheduleCapture() {
      guard active, capture == nil, let url = rootWebView?.url ?? lastDocumentURL, let profile
      else { return }
      let navigation = navigationStamp
      let cookies = cookieStamp
      capture = Task { [weak self] in
        guard let self else { return }
        await self.inspect(url: url, profile: profile, navigation: navigation, cookies: cookies)
      }
    }

    private func inspect(url: URL, profile: BrowserProfile, navigation: UUID, cookies: UUID) async {
      guard let cookieStore else {
        capture = nil
        return
      }
      let all = await cookieStore.allCookies()
      capture = nil
      guard active, !Task.isCancelled else { return }
      guard navigation == navigationStamp, cookies == cookieStamp else {
        scheduleCapture()
        return
      }
      let records = all.compactMap { cookie -> CookieRecord? in
        guard
          cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            == "x.com"
        else { return nil }
        return try? CookieRecord(cookie)
      }
      do {
        let candidate = try WebIdentity.candidate(cookies: records, profile: profile, at: url)
        active = false
        stopWaitingForForm()
        releaseViews()
        state.phase = .saving
        state.isLoading = false
        state.failure = nil
        state.canRetry = false
        onCandidate?(candidate)
      } catch WebIdentityError.identityUnavailable {
        fail(.identityUnavailable)
      } catch WebIdentityError.ambiguousIdentity { fail(.identityUnavailable) } catch {
        // A flow page or an incomplete Cookie set remains a normal interactive login.
      }
    }

    public func webView(
      _ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!
    ) {
      guard active, webView === rootWebView else { return }
      navigationStamp = UUID()
      lastDocumentURL = nil
      state.isLanding = false
      state.isLoading = true
      stopWaitingForForm()
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
      guard active else { return }
      if webView === rootWebView {
        shownPage = true
        lastDocumentURL = webView.url
        state.host = webView.url?.host ?? "x.com"
        state.isLoading = false
        waitForForm(in: webView)
      } else if let index = popups.firstIndex(where: { $0 === webView }) {
        popupControllers[index].title = webView.url?.host
      }
      scheduleCapture()
    }

    public func webView(
      _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
      decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
      guard active, let url = navigationAction.request.url else {
        decisionHandler(.cancel)
        return
      }
      let mainFrame = navigationAction.targetFrame?.isMainFrame != false
      let source = navigationAction.sourceFrame.securityOrigin
      let trustedSource = navigationPolicy.trusts(
        scheme: source.protocol, host: source.host, port: source.port)
      guard navigationPolicy.allows(url, mainFrame: mainFrame, trustedBlank: trustedSource) else {
        // X pages try to open the X app through custom schemes; once a page is on screen that is
        // cancelled quietly. A downgrade, or a redirect before any page appears, is reported.
        if mainFrame, webView === rootWebView,
          WebAuthenticationNavigation.reportsRejection(url, shownPage: shownPage)
        {
          fail(.unsupportedNavigation)
        }
        decisionHandler(.cancel)
        return
      }
      if mainFrame, webView === rootWebView { state.host = url.host ?? state.host }
      decisionHandler(.allow)
    }

    public func webView(
      _ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
      decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void
    ) {
      guard active, let url = navigationResponse.response.url,
        navigationPolicy.allows(
          url, mainFrame: navigationResponse.isForMainFrame,
          trustedBlank: popups.contains { $0 === webView })
      else {
        if active, navigationResponse.isForMainFrame, webView === rootWebView {
          fail(.unsupportedNavigation)
        }
        decisionHandler(.cancel)
        return
      }
      decisionHandler(.allow)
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
    ) { navigationFailed(error, in: webView) }
    public func webView(
      _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
      withError error: any Error
    ) { navigationFailed(error, in: webView) }

    private func navigationFailed(_ error: any Error, in webView: WKWebView) {
      guard active else { return }
      switch WebNavigationFailure.classify(error) {
      case .ignore: return
      case .tls: fail(.tls)
      case .connection:
        if webView === rootWebView {
          fail(.connection)
        } else {
          webViewDidClose(webView)
        }
      }
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
      guard active else { return }
      if webView === rootWebView {
        fail(.webProcess)
      } else {
        webViewDidClose(webView)
      }
    }

    public func webView(
      _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
      for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
      let source = navigationAction.sourceFrame.securityOrigin
      guard active, navigationAction.targetFrame == nil, popups.count < 2,
        let url = navigationAction.request.url,
        navigationPolicy.allowsPopup(
          url, scheme: source.protocol, host: source.host, port: source.port)
      else { return nil }
      configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: contextID)
      configuration.userContentController.removeScriptMessageHandler(
        forName: WebLoginScripts.feedbackHandlerName)
      configuration.userContentController.add(
        WebLoginFeedbackProxy(owner: self), name: WebLoginScripts.feedbackHandlerName)
      WebLoginScripts.install(
        on: configuration.userContentController, includeLandingGuard: false)
      let popup = WKWebView(frame: .zero, configuration: configuration)
      popup.customUserAgent = profile?.userAgent
      popup.navigationDelegate = self
      popup.uiDelegate = self
      let controller = UIViewController()
      controller.view = popup
      controller.title = navigationAction.request.url?.host
      controller.navigationItem.rightBarButtonItem = UIBarButtonItem(
        systemItem: .close,
        primaryAction: UIAction { [weak self, weak popup] _ in
          if let popup { self?.webViewDidClose(popup) }
        })
      let navigation = UINavigationController(rootViewController: controller)
      navigation.presentationController?.delegate = self
      popups.append(popup)
      popupControllers.append(controller)
      (presentedViewController ?? self).present(navigation, animated: true)
      return popup
    }

    public func presentationControllerDidDismiss(
      _ presentationController: UIPresentationController
    ) {
      let presented = presentationController.presentedViewController
      guard
        let index = popupControllers.firstIndex(where: {
          $0.navigationController === presented || $0 === presented
        })
      else { return }
      webViewDidClose(popups[index])
    }

    public func webViewDidClose(_ webView: WKWebView) {
      guard let index = popups.firstIndex(where: { $0 === webView }) else { return }
      webView.configuration.userContentController.removeScriptMessageHandler(
        forName: WebLoginScripts.feedbackHandlerName)
      webView.stopLoading()
      webView.navigationDelegate = nil
      webView.uiDelegate = nil
      let controller = popupControllers.remove(at: index)
      controller.navigationController?.presentationController?.delegate = nil
      controller.view = UIView()
      if controller.presentingViewController != nil
        || controller.navigationController?.presentingViewController != nil
      {
        controller.navigationController?.dismiss(animated: true)
      }
      popups.remove(at: index)
      lastDocumentURL = rootWebView?.url
      state.host = rootWebView?.url?.host ?? state.host
      scheduleCapture()
    }

    public func webView(
      _ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
      initiatedByFrame frame: WKFrameInfo,
      completionHandler: @escaping @MainActor @Sendable () -> Void
    ) {
      let host = dialogHost
      guard active, pendingDialogCancel == nil, !(host is UIAlertController) else {
        completionHandler()
        return
      }
      var completed = false
      let complete: @MainActor () -> Void = { [weak self] in
        guard !completed else { return }
        completed = true
        self?.pendingDialogAlert = nil
        self?.pendingDialogCancel = nil
        completionHandler()
      }
      let alert = UIAlertController(
        title: frame.securityOrigin.host, message: message, preferredStyle: .alert)
      alert.addAction(
        UIAlertAction(title: String(localized: "OK"), style: .default) { _ in complete() })
      pendingDialogAlert = alert
      pendingDialogCancel = complete
      host.present(alert, animated: true)
    }

    public func webView(
      _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
      initiatedByFrame frame: WKFrameInfo,
      completionHandler: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
      let host = dialogHost
      guard active, pendingDialogCancel == nil, !(host is UIAlertController) else {
        completionHandler(false)
        return
      }
      var completed = false
      let complete: @MainActor (Bool) -> Void = { [weak self] accepted in
        guard !completed else { return }
        completed = true
        self?.pendingDialogAlert = nil
        self?.pendingDialogCancel = nil
        completionHandler(accepted)
      }
      let alert = UIAlertController(
        title: frame.securityOrigin.host, message: message, preferredStyle: .alert)
      alert.addAction(
        UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in
          complete(false)
        })
      alert.addAction(
        UIAlertAction(title: String(localized: "OK"), style: .default) { _ in
          complete(true)
        })
      pendingDialogAlert = alert
      pendingDialogCancel = { complete(false) }
      host.present(alert, animated: true)
    }

    fileprivate func handleFeedback(_ message: WebLoginFeedbackMessage) {
      guard active else { return }
      switch message {
      case .passkeyUnavailable:
        state.notice = .passkeyUnavailable
      case .landing(let hidden):
        state.isLanding = hidden
        if hidden { scheduleCapture() }
      }
    }

    private var dialogHost: UIViewController {
      var current: UIViewController = self
      while let presented = current.presentedViewController { current = presented }
      return (current as? UINavigationController)?.visibleViewController ?? current
    }
  }

  private final class WebLoginFeedbackProxy: NSObject, WKScriptMessageHandler {
    private weak var owner: WebLoginController?
    init(owner: WebLoginController) { self.owner = owner }
    func userContentController(
      _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
    ) {
      guard let parsed = WebLoginScripts.parseFeedback(message.body) else { return }
      owner?.handleFeedback(parsed)
    }
  }
#endif
