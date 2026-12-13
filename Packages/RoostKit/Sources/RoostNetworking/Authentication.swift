public import Foundation
public import RoostCredentials
public import RoostIdentity

public enum AuthenticationError: Error, Sendable {
  case unavailable, mismatchedCredential, wrongTarget, inconsistentProfile, invalidHeader
}

public struct NetworkOrigin: Hashable, Sendable {
  public let scheme: String
  public let host: String
  public let port: Int

  public init(_ url: URL) throws {
    guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let scheme = c.scheme?.lowercased(),
      ["https", "http", "wss", "ws"].contains(scheme), let host = c.host?.lowercased(),
      !host.isEmpty,
      c.user == nil, c.password == nil
    else { throw AuthenticationError.wrongTarget }
    self.scheme = scheme
    self.host = host
    self.port = c.port ?? (["https", "wss"].contains(scheme) ? 443 : 80)
  }
}

/// Coherent set of non-credential request headers scoped to an explicit set of HTTPS/WSS origins.
/// Browser and native client headers cannot be mixed arbitrarily: reserved auth/transport headers
/// and native client identity headers are rejected here so authentication stays under one policy.
public struct HeaderProfile: Sendable {
  public let name: String
  public let version: Int
  public let origins: Set<NetworkOrigin>
  public let headers: [String: String]

  public init(
    name: String, version: Int, origins: Set<NetworkOrigin>, headers: [String: String]
  ) throws {
    guard !name.isEmpty, version > 0, !origins.isEmpty else {
      throw AuthenticationError.inconsistentProfile
    }
    let reserved: Set<String> = [
      "authorization", "cookie", "x-csrf-token", "host", "content-type", "content-length",
      "x-client-transaction-id",
    ]
    for (key, value) in headers {
      try HeaderValidation.check(name: key, value: value)
      guard !reserved.contains(key.lowercased()) else {
        throw AuthenticationError.inconsistentProfile
      }
      if HeaderValidation.nativeClientHeader(key) {
        throw AuthenticationError.inconsistentProfile
      }
    }
    guard Set(headers.keys.map { $0.lowercased() }).count == headers.count else {
      throw AuthenticationError.inconsistentProfile
    }
    self.name = name
    self.version = version
    self.origins = origins
    self.headers = headers
  }

  /// A reviewed record's `x-twitter-client-language` keeps the value its capture saw ("en"); X
  /// names the topics and timelines it supplies in that language, so it follows Roost's own.
  public static func browser(
    _ profile: BrowserProfile, origins: Set<NetworkOrigin>, extras: [String: String] = [:],
    clientLanguage: String = xClientLanguage(Bundle.main.preferredLocalizations.first)
  ) throws -> HeaderProfile {
    guard extras.keys.allSatisfy({ !["user-agent", "accept-language"].contains($0.lowercased()) })
    else { throw AuthenticationError.inconsistentProfile }
    var headers = extras
    if let key = headers.keys.first(where: { $0.lowercased() == "x-twitter-client-language" }) {
      headers[key] = clientLanguage
    }
    headers["User-Agent"] = profile.userAgent
    headers["Accept-Language"] = profile.acceptLanguage
    return try HeaderProfile(
      name: "browser", version: profile.version, origins: origins, headers: headers)
  }

  /// X's code for an interface localization: its `lang` values, lowercased as the web client
  /// sends them. Roost ships Simplified Chinese and English only.
  public static func xClientLanguage(_ localization: String?) -> String {
    localization?.lowercased().hasPrefix("zh") == true ? "zh-cn" : "en"
  }
}

enum HeaderValidation {
  /// Native client identity headers never go out under a browser profile. The web client itself
  /// sends `x-twitter-client-language` (observed 2026-09-26), so that one stays allowed.
  static func nativeClientHeader(_ name: String) -> Bool {
    let name = name.lowercased()
    return name.hasPrefix("x-twitter-client") && name != "x-twitter-client-language"
  }

  static func check(name: String, value: String) throws {
    let separators = Set("()<>@,;:\\\"/[]?={} \t".utf8)
    guard !name.isEmpty, name.utf8.allSatisfy({ $0 > 32 && $0 < 127 && !separators.contains($0) }),
      value.unicodeScalars.allSatisfy({ $0.isASCII && $0.value >= 32 && $0.value < 127 })
    else { throw AuthenticationError.invalidHeader }
  }
}

public enum AuthenticationPayload: Sendable, CustomStringConvertible {
  public var description: String { "AuthenticationPayload([redacted])" }
  case anonymous
  case cookie(CookieHeaderSnapshot, bearer: String?, transactionID: String?)
}

public struct AuthenticationMaterial: Sendable, CustomStringConvertible {
  public let reference: CredentialRef?
  public let target: URL
  public let payload: AuthenticationPayload
  public var description: String { "AuthenticationMaterial([redacted])" }

  public init(reference: CredentialRef?, target: URL, payload: AuthenticationPayload) {
    self.reference = reference
    self.target = target
    self.payload = payload
  }
}

/// Applies a header profile and credential snapshot to a single HTTPS/WSS request.
/// Rejects mismatched targets, origins, credential references or pre-populated auth headers so
/// Cookie, CSRF token and bearer/transaction headers always come from one consistent snapshot.
public enum RequestAuthenticator {
  public static func apply(
    to original: URLRequest, profile: HeaderProfile, expected: CredentialRef?,
    material: AuthenticationMaterial
  ) throws -> URLRequest {
    guard let url = original.url, url.absoluteString == material.target.absoluteString,
      profile.origins.contains(try NetworkOrigin(url)),
      ["https", "wss"].contains(url.scheme?.lowercased() ?? "")
    else { throw AuthenticationError.wrongTarget }
    guard material.reference == expected, expected?.account.id.userID.isEmpty != true else {
      throw AuthenticationError.mismatchedCredential
    }
    var request = original
    for (key, value) in original.allHTTPHeaderFields ?? [:] {
      try HeaderValidation.check(name: key, value: value)
      let key = key.lowercased()
      guard key != "cookie", key != "x-csrf-token", key != "x-client-transaction-id" else {
        throw AuthenticationError.inconsistentProfile
      }
      if HeaderValidation.nativeClientHeader(key) {
        throw AuthenticationError.inconsistentProfile
      }
    }
    for (key, value) in profile.headers { request.setValue(value, forHTTPHeaderField: key) }
    let explicit = request.value(forHTTPHeaderField: "Authorization")
    switch material.payload {
    case .anonymous:
      guard expected == nil, explicit == nil else {
        throw AuthenticationError.inconsistentProfile
      }
    case .cookie(let snapshot, let bearer, let transactionID):
      guard expected == snapshot.credential, expected?.mode == .cookie, expected?.audience == .xWeb
      else { throw AuthenticationError.mismatchedCredential }
      request.setValue(snapshot.cookie, forHTTPHeaderField: "Cookie")
      if let csrf = snapshot.csrf {
        request.setValue(csrf, forHTTPHeaderField: "x-csrf-token")
      }
      if explicit == nil, let bearer {
        request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
      }
      if let transactionID {
        request.setValue(transactionID, forHTTPHeaderField: "x-client-transaction-id")
      }
    }
    for (key, value) in request.allHTTPHeaderFields ?? [:] {
      try HeaderValidation.check(name: key, value: value)
    }
    return request
  }
}
