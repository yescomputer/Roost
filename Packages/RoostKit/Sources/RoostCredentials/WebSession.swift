public import Foundation
public import RoostIdentity

public enum WebIdentityError: Error, Sendable {
  case untrustedPage, notAuthenticated, identityUnavailable, ambiguousIdentity, invalidPayload
}

public struct WebLoginCandidate: Sendable, CustomStringConvertible {
  public let account: AccountID
  public let cookies: [CookieRecord]
  public let profile: BrowserProfile
  public let sourceURL: URL
  public var description: String { "WebLoginCandidate([redacted])" }
}

public struct WebSessionPayload: Sendable, Codable {
  public let formatVersion: Int
  public let cookieJar: CookieJarSnapshot
  public let profile: BrowserProfile

  public init(cookieJar: CookieJarSnapshot, profile: BrowserProfile) {
    formatVersion = 1
    self.cookieJar = cookieJar
    self.profile = profile
  }

  /// `newerVault` accepts a Cookie rotation committed to the vault before its metadata update.
  /// The payload may then only be ahead of the metadata, never behind it or for another account.
  public func validated(for metadata: AccountMetadata, newerVault: Bool = false) throws -> CookieJar
  {
    let exact =
      cookieJar.account == metadata.credential.account
      && cookieJar.revision == metadata.credential.revision
    let ahead =
      cookieJar.account.sessionGeneration >= metadata.credential.account.sessionGeneration
      && cookieJar.revision > metadata.credential.revision
    guard formatVersion == 1, cookieJar.account.id == metadata.registration.id,
      newerVault ? ahead : exact
    else {
      throw WebIdentityError.invalidPayload
    }
    return try CookieJar(restoring: cookieJar)
  }
}

public enum WebIdentity {
  /// twid is a locally observed identity candidate, not proof of remote API compatibility.
  public static func candidate(
    cookies: [CookieRecord], profile: BrowserProfile, at url: URL,
    now: Date = Date()
  ) throws(WebIdentityError) -> WebLoginCandidate {
    guard url.scheme == "https", url.host?.lowercased() == "x.com", url.user == nil,
      url.password == nil,
      url.port == nil || url.port == 443, !url.path.hasPrefix("/i/flow/")
    else { throw .untrustedPage }
    let eligible = cookies.filter {
      $0.domain == "x.com" && $0.path == "/" && ($0.expires.map { $0 > now } ?? true)
    }
    func unique(_ name: String) throws(WebIdentityError) -> String? {
      let matches = eligible.filter { $0.name == name }
      let values = Set(matches.map(\.value))
      guard values.count <= 1 else { throw .ambiguousIdentity }
      return matches.first?.value
    }
    guard let token = try unique("auth_token"), !token.isEmpty,
      let csrf = try unique("ct0"), !csrf.isEmpty,
      eligible.filter({ $0.name == "auth_token" || $0.name == "ct0" }).allSatisfy(\.secure)
    else {
      throw .notAuthenticated
    }
    guard var twid = try unique("twid") else { throw .identityUnavailable }
    if let decoded = twid.removingPercentEncoding { twid = decoded }
    if twid.first == "\"", twid.last == "\"" { twid = String(twid.dropFirst().dropLast()) }
    guard twid.hasPrefix("u=") else { throw .identityUnavailable }
    let id = String(twid.dropFirst(2))
    guard !id.isEmpty, id.utf8.count <= 128,
      id.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 })
    else {
      throw .identityUnavailable
    }
    return WebLoginCandidate(
      account: AccountID(userID: id), cookies: eligible, profile: profile, sourceURL: url)
  }
}
