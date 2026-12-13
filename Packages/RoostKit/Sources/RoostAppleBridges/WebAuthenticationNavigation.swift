public import Foundation
import RoostNetworking

/// Enforces top-level navigation boundaries independently of system TLS trust evaluation (which
/// never overrides certificate errors or pins certificates). Login main documents are restricted
/// to default-port HTTPS X/Twitter domains plus exact `accounts.google.com` and Apple sign-in
/// hosts (`appleid.apple.com`, `idmsa.apple.com`, `account.apple.com`); challenge pages stay pinned to the request's captured HTTPS origin and
/// port. HTTPS captcha subframes can load third-party providers, but foreign subframes can never
/// open account-backed popups or trusted blank popups.
public nonisolated struct WebAuthenticationNavigation: Sendable {
  private let challengeOrigin: NetworkOrigin?
  private let isChallenge: Bool
  private let loginValidationOrigin: NetworkOrigin?

  public init() {
    challengeOrigin = nil
    isChallenge = false
    loginValidationOrigin = nil
  }

  public init(challenge page: URL) {
    challengeOrigin = try? NetworkOrigin(page)
    isChallenge = true
    loginValidationOrigin = nil
  }

  #if DEBUG
    init(loginValidationPort: UInt16) {
      challengeOrigin = nil
      isChallenge = false
      loginValidationOrigin = try? NetworkOrigin(
        WebLoginValidationEndpoint.url(port: loginValidationPort))
    }
  #endif

  public func allows(_ url: URL, mainFrame: Bool, trustedBlank: Bool = false) -> Bool {
    if url.absoluteString == "about:blank" { return !mainFrame || trustedBlank }
    // Turnstile creates inline documents inside its HTTPS frame. They never become a
    // trusted top-level document or popup, even when their parent is an authentication origin.
    if url.absoluteString == "about:srcdoc" { return !mainFrame }
    guard url.scheme?.lowercased() == "https", let origin = try? NetworkOrigin(url) else {
      return false
    }
    return !mainFrame || trusts(origin)
  }

  public func allowsPopup(_ url: URL, scheme: String, host: String, port: Int) -> Bool {
    guard trusts(scheme: scheme, host: host, port: port) else { return false }
    return allows(url, mainFrame: true, trustedBlank: true)
  }

  public static func reportsRejection(_ url: URL, shownPage: Bool) -> Bool {
    guard shownPage, let scheme = url.scheme?.lowercased(),
      !["https", "http", "about"].contains(scheme), url.user == nil, url.password == nil
    else { return true }
    return false
  }

  public func trusts(scheme: String, host: String, port: Int) -> Bool {
    // A first navigation can originate in an opaque document with an empty protocol.
    // URLComponents setters trap on invalid schemes or negative ports, before URL validation.
    guard scheme.lowercased() == "https", !host.isEmpty, (0...65_535).contains(port) else {
      return false
    }
    var components = URLComponents()
    components.scheme = "https"
    components.host = host
    components.port = port == 0 ? nil : port
    guard let url = components.url, let origin = try? NetworkOrigin(url) else { return false }
    return trusts(origin)
  }

  private func trusts(_ origin: NetworkOrigin) -> Bool {
    guard origin.scheme == "https" else { return false }
    if isChallenge { return origin == challengeOrigin }
    if origin == loginValidationOrigin { return true }
    guard origin.port == 443 else { return false }
    return ["x.com", "twitter.com"].contains { host in
      origin.host == host || origin.host.hasSuffix("." + host)
    }
      || [
        "accounts.google.com", "appleid.apple.com", "idmsa.apple.com", "account.apple.com",
      ].contains(origin.host)
  }
}

public nonisolated enum WebNavigationFailure: Sendable, Equatable {
  case ignore, tls, connection

  public static func classify(_ error: any Error) -> Self {
    let error = error as NSError
    // WebKit reports this after a navigation our policy cancelled.
    let frameLoadInterrupted = 102
    if (error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled)
      || (error.domain == "WebKitErrorDomain" && error.code == frameLoadInterrupted)
    {
      return .ignore
    }
    let tlsCodes = [
      NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
      NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
      NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected,
      NSURLErrorClientCertificateRequired,
    ]
    return error.domain == NSURLErrorDomain && tlsCodes.contains(error.code) ? .tls : .connection
  }
}
