public import Foundation
public import RoostIdentity

public enum ProfileResolutionSource: Sendable { case cached, runtime, fallback }
public enum ProfileCacheError: Error, Sendable { case superseded }
public struct ProfileResolution: Sendable {
  public let profile: BrowserProfile
  public let source: ProfileResolutionSource
}

/// X sends a sign-in inside an embedded browser to Safari unless the user agent carries Safari's
/// own tokens: observed 2026-09-25, the default WKWebView agent on iOS 18.6 is redirected to an
/// `x-safari-https://` URL while Safari's form receives the login page. Login WebViews therefore
/// present Safari's mobile form for the running system, and the account profile is read from
/// that same WebView so requests and verification pages keep the agent the session began with.
public nonisolated enum SafariUserAgent {
  public static func applicationName(systemVersion: String) -> String {
    let parts = systemVersion.split(separator: ".").prefix(2).compactMap { Int($0) }
    let major = parts.first ?? 18
    let minor = parts.count > 1 ? parts[1] : 0
    return "Version/\(major).\(minor) Mobile/15E148 Safari/604.1"
  }
}

@MainActor
public final class BrowserProfileCache {
  private var values: [UUID: BrowserProfile] = [:]
  private var attempts: [UUID: UUID] = [:]
  private let lifetime: TimeInterval
  private let fallback =
    "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) "
    + SafariUserAgent.applicationName(systemVersion: "18.0")

  public init(lifetime: TimeInterval = 86_400) { self.lifetime = lifetime }

  public func profile(
    contextID: UUID, acceptLanguage: String, now: Date = Date(),
    readRuntime: () async throws -> String
  ) async throws -> ProfileResolution {
    if let cached = values[contextID], cached.acceptLanguage == acceptLanguage,
      cached.isFresh(at: now, lifetime: lifetime)
    {
      return ProfileResolution(profile: cached, source: .cached)
    }
    let profile: BrowserProfile
    let source: ProfileResolutionSource
    let attempt = UUID()
    attempts[contextID] = attempt
    do {
      profile = try await BrowserProfile(
        userAgent: readRuntime(), acceptLanguage: acceptLanguage, source: .runtime, capturedAt: now)
      source = .runtime
    } catch is CancellationError { throw CancellationError() } catch {
      profile = try BrowserProfile(
        userAgent: fallback, acceptLanguage: acceptLanguage, source: .fallback, capturedAt: now)
      source = .fallback
    }
    try Task.checkCancellation()
    guard attempts[contextID] == attempt else { throw ProfileCacheError.superseded }
    values[contextID] = profile
    return ProfileResolution(profile: profile, source: source)
  }

  public func invalidate(contextID: UUID) {
    values.removeValue(forKey: contextID)
    attempts.removeValue(forKey: contextID)
  }
}
