public import Foundation
public import RoostIdentity

public enum CookieError: Error, Sendable {
  case malformed, untrustedOrigin, missingAuthentication, missingCSRF, superseded, revisionExhausted
}

public struct CookieRecord: Sendable, Codable, Equatable, CustomStringConvertible {
  public let name: String
  public let value: String
  public let domain: String
  public let path: String
  public let hostOnly: Bool
  public let secure: Bool
  public let httpOnly: Bool
  public let expires: Date?

  public var description: String { "CookieRecord([redacted])" }

  public init(
    name: String, value: String, domain: String, path: String = "/",
    hostOnly: Bool = false, secure: Bool = true, httpOnly: Bool = true,
    expires: Date? = nil
  ) throws(CookieError) {
    let forbiddenName = CharacterSet(charactersIn: "()<>@,;:\\\"/[]?={} \t\r\n")
    let normalizedDomain =
      domain.hasPrefix(".") ? String(domain.dropFirst()).lowercased() : domain.lowercased()
    let innerValue: Substring =
      if value.count >= 2, value.first == "\"", value.last == "\"" {
        value.dropFirst().dropLast()
      } else {
        value[...]
      }
    guard !name.isEmpty,
      name.unicodeScalars.allSatisfy({
        $0.isASCII && !forbiddenName.contains($0) && $0.value > 31 && $0.value != 127
      }),
      innerValue.unicodeScalars.allSatisfy({
        $0.isASCII && $0.value >= 32 && $0.value != 127 && $0 != ";" && $0 != "\"" && $0 != "\\"
      }),
      !normalizedDomain.isEmpty, !normalizedDomain.hasPrefix("."), !normalizedDomain.hasSuffix("."),
      normalizedDomain.unicodeScalars.allSatisfy({
        CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-").contains($0)
      }),
      !normalizedDomain.contains(".."), path.hasPrefix("/"),
      !name.hasPrefix("__Secure-") || secure,
      !name.hasPrefix("__Host-") || (secure && hostOnly && path == "/")
    else { throw .malformed }
    self.name = name
    self.value = value
    self.domain = normalizedDomain
    self.path = path
    self.hostOnly = hostOnly
    self.secure = secure
    self.httpOnly = httpOnly
    self.expires = expires
  }

  private enum CodingKeys: String, CodingKey {
    case name, value, domain, path, hostOnly, secure, httpOnly, expires
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(
      name: container.decode(String.self, forKey: .name),
      value: container.decode(String.self, forKey: .value),
      domain: container.decode(String.self, forKey: .domain),
      path: container.decode(String.self, forKey: .path),
      hostOnly: container.decode(Bool.self, forKey: .hostOnly),
      secure: container.decode(Bool.self, forKey: .secure),
      httpOnly: container.decode(Bool.self, forKey: .httpOnly),
      expires: container.decodeIfPresent(Date.self, forKey: .expires))
  }

  fileprivate var key: Key { Key(name: name, domain: domain, path: path) }
  fileprivate struct Key: Hashable {
    let name: String
    let domain: String
    let path: String
  }

  fileprivate func matches(url: URL, now: Date) -> Bool {
    guard let host = url.host?.lowercased(), expires.map({ $0 > now }) ?? true,
      !secure || url.scheme?.lowercased() == "https"
    else { return false }
    guard host == domain || (!hostOnly && host.hasSuffix("." + domain)) else { return false }
    let requestPath = url.path.isEmpty ? "/" : url.path
    return requestPath == path
      || (requestPath.hasPrefix(path)
        && (path.hasSuffix("/") || requestPath.dropFirst(path.count).hasPrefix("/")))
  }
}

extension CookieRecord {
  /// Converts a platform cookie. `hostOnly` follows the Domain attribute: Foundation and WebKit
  /// keep a leading dot only when the server declared one.
  public init(_ cookie: HTTPCookie) throws(CookieError) {
    try self.init(
      name: cookie.name, value: cookie.value, domain: cookie.domain, path: cookie.path,
      hostOnly: !cookie.domain.hasPrefix("."), secure: cookie.isSecure,
      httpOnly: cookie.isHTTPOnly, expires: cookie.expiresDate)
  }

  /// Applies Foundation's Set-Cookie parsing for the final response URL. A cookie outside the
  /// jar's safe syntax is dropped on its own instead of discarding the rest of the response.
  public static func responseCookies(_ header: String, for url: URL) -> [CookieRecord] {
    HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: url).compactMap {
      try? CookieRecord($0)
    }
  }

  /// Converts a non-expired cookie record back to a Foundation `HTTPCookie` for synchronizing into
  /// an isolated `WKHTTPCookieStore`. Preserves domain-matching semantics (`hostOnly == false` keeps
  /// the leading dot) and security attributes.
  public func httpCookie(now: Date = Date()) -> HTTPCookie? {
    if let expires, expires <= now { return nil }
    var properties: [HTTPCookiePropertyKey: Any] = [
      .name: name,
      .value: value,
      .domain: hostOnly ? domain : "." + domain,
      .path: path,
    ]
    if secure { properties[.secure] = "TRUE" }
    if let expires { properties[.expires] = expires }
    return HTTPCookie(properties: properties)
  }
}

public struct CookieHeaderSnapshot: Sendable, CustomStringConvertible {
  public let credential: CredentialRef
  public let cookie: String
  public let csrf: String?
  public var description: String { "CookieHeaderSnapshot([redacted])" }
}

public struct CookieJarSnapshot: Sendable, Codable, Equatable {
  public let account: AccountRef
  /// Orders persisted snapshots of one jar; it is not part of request ownership.
  public let revision: UInt64
  public let cookies: [CookieRecord]
}

/// Account-scoped Cookie store for X web sessions.
/// Cookie updates are bound to the originating account session, require HTTPS on allowed domains,
/// and enforce the `Secure` flag on `auth_token` and `ct0`. A cookie outside the response origin
/// is dropped on its own. Routine cookies (for example bot-management or personalization values)
/// are absorbed in place; a change to a `persistedNames` cookie follows a two-phase
/// persist-then-install flow (`proposeMerge` -> Keychain write -> `install`) so an older snapshot
/// cannot overwrite a newer one. Neither changes the credential a request was granted: the
/// credential revision is fixed for the session and only the stored revision advances.
public actor CookieJar {
  /// Cookies whose change must be persisted before any request can observe it: the session's
  /// authentication cookies and the clearance of a completed web verification.
  public static let persistedNames: Set<String> = ["auth_token", "ct0", "twid", "cf_clearance"]

  private var account: AccountRef
  private var revision: UInt64
  /// The stored revision the session's credential was granted at: set by the first installed
  /// snapshot (login) or a restored one, and unchanged by later rotations.
  private var credentialRevision: UInt64
  private var cookies: [CookieRecord.Key: CookieRecord]
  private let allowedDomains: Set<String>

  public init(account: AccountRef, allowedDomains: Set<String> = ["x.com", "twitter.com"]) {
    self.account = account
    self.allowedDomains = Set(allowedDomains.map { $0.lowercased() })
    revision = 0
    credentialRevision = 0
    cookies = [:]
  }

  public init(
    restoring snapshot: CookieJarSnapshot, allowedDomains: Set<String> = ["x.com", "twitter.com"]
  ) throws(CookieError) {
    let domains = Set(allowedDomains.map { $0.lowercased() })
    guard snapshot.revision > 0 || snapshot.cookies.isEmpty else { throw .malformed }
    var restored: [CookieRecord.Key: CookieRecord] = [:]
    for cookie in snapshot.cookies {
      guard domains.contains(where: { cookie.domain == $0 || cookie.domain.hasSuffix("." + $0) }),
        restored[cookie.key] == nil,
        !["auth_token", "ct0"].contains(cookie.name) || cookie.secure
      else { throw .malformed }
      restored[cookie.key] = cookie
    }
    account = snapshot.account
    revision = snapshot.revision
    credentialRevision = snapshot.revision
    cookies = restored
    self.allowedDomains = domains
  }

  private var reference: CredentialRef {
    CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: credentialRevision)
  }

  public func currentReference() -> CredentialRef { reference }

  @discardableResult
  public func merge(
    _ incoming: [CookieRecord], from source: URL, expected: CredentialRef, now: Date = Date()
  ) throws(CookieError) -> CredentialRef {
    guard let proposal = try proposeMerge(incoming, from: source, expected: expected, now: now)
    else { return reference }
    return try install(proposal)
  }

  /// Applies routine cookie changes in place and returns the next stored snapshot only when a
  /// `persistedNames` cookie changes, without installing it, so a caller can persist it first.
  /// Cookies the response origin may not set are skipped individually.
  public func proposeMerge(
    _ incoming: [CookieRecord], from source: URL, expected: CredentialRef, now: Date = Date()
  ) throws(CookieError) -> CookieJarSnapshot? {
    guard expected == reference else { throw .superseded }
    guard source.scheme?.lowercased() == "https", let host = source.host?.lowercased(),
      allowedDomains.contains(where: { host == $0 || host.hasSuffix("." + $0) })
    else { throw .untrustedOrigin }
    var next = cookies
    for cookie in incoming {
      let allowed = allowedDomains.contains {
        cookie.domain == $0 || cookie.domain.hasSuffix("." + $0)
      }
      guard allowed,
        host == cookie.domain || (!cookie.hostOnly && host.hasSuffix("." + cookie.domain)),
        !["auth_token", "ct0"].contains(cookie.name) || cookie.secure
      else { continue }
      if let expiry = cookie.expires, expiry <= now {
        next.removeValue(forKey: cookie.key)
      } else {
        next[cookie.key] = cookie
      }
    }
    guard next != cookies else { return nil }
    guard Self.persisted(next) != Self.persisted(cookies) else {
      cookies = next
      return nil
    }
    guard revision < UInt64.max else { throw .revisionExhausted }
    return CookieJarSnapshot(account: account, revision: revision + 1, cookies: Self.sorted(next))
  }

  private static func persisted(_ cookies: [CookieRecord.Key: CookieRecord])
    -> [CookieRecord.Key: CookieRecord]
  {
    cookies.filter { persistedNames.contains($0.key.name) }
  }

  /// Installs a proposal only if no other revision was installed after it was computed.
  /// A newer session generation is kept; the proposal cannot move ownership backwards.
  public func install(_ proposal: CookieJarSnapshot) throws(CookieError) -> CredentialRef {
    guard proposal.account.id == account.id,
      proposal.account.sessionGeneration <= account.sessionGeneration,
      revision < UInt64.max, proposal.revision == revision + 1
    else { throw .superseded }
    var next: [CookieRecord.Key: CookieRecord] = [:]
    for cookie in proposal.cookies {
      guard
        allowedDomains.contains(where: { cookie.domain == $0 || cookie.domain.hasSuffix("." + $0) }
        ),
        next[cookie.key] == nil, !["auth_token", "ct0"].contains(cookie.name) || cookie.secure
      else { throw .malformed }
      next[cookie.key] = cookie
    }
    cookies = next
    revision = proposal.revision
    if credentialRevision == 0 { credentialRevision = proposal.revision }
    return reference
  }

  /// Derives the `Cookie` header and matching `x-csrf-token` (`ct0`) from the same jar revision.
  /// Both values always come from one consistent snapshot so CSRF never drifts from the active
  /// session cookies. When `requireCSRF` is false (session restore and web-document bootstrap), a
  /// valid `auth_token` alone is enough so the server can issue a fresh `ct0` via `Set-Cookie`.
  public func authentication(for url: URL, requireCSRF: Bool = true, now: Date = Date())
    throws(CookieError) -> CookieHeaderSnapshot
  {
    guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
      allowedDomains.contains(where: { host == $0 || host.hasSuffix("." + $0) })
    else { throw .untrustedOrigin }
    let matches = cookies.values.filter { $0.matches(url: url, now: now) }.sorted {
      if $0.path.count != $1.path.count { return $0.path.count > $1.path.count }
      if $0.domain != $1.domain { return $0.domain < $1.domain }
      return $0.name < $1.name
    }
    guard matches.contains(where: { $0.name == "auth_token" && !$0.value.isEmpty }) else {
      throw .missingAuthentication
    }
    let csrf = matches.first(where: { $0.name == "ct0" && !$0.value.isEmpty })?.value
    if requireCSRF, csrf == nil { throw .missingCSRF }
    return CookieHeaderSnapshot(
      credential: reference,
      cookie: matches.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), csrf: csrf)
  }

  public func snapshot() -> CookieJarSnapshot {
    CookieJarSnapshot(account: account, revision: revision, cookies: Self.sorted(cookies))
  }

  /// Non-expired cookies currently held by this jar, sorted deterministically for syncing into the
  /// account's isolated WebKit data store before opening an in-app web flow.
  public func activeCookies(now: Date = Date()) -> [CookieRecord] {
    Self.sorted(cookies).filter { cookie in
      cookie.expires.map { $0 > now } ?? true
    }
  }

  /// Extracts the numeric X user ID from the active `twid` cookie matching `origin`, if present and
  /// unambiguous. Used for runtime session identity cross-checks without trusting page markup alone.
  public func twidUserID(for origin: URL, now: Date = Date()) -> String? {
    let matches = cookies.values.filter { $0.name == "twid" && $0.matches(url: origin, now: now) }
    let parsed = Set(matches.compactMap { WebIdentity.parseTWID($0.value) })
    return parsed.count == 1 ? parsed.first : nil
  }

  private static func sorted(_ cookies: [CookieRecord.Key: CookieRecord]) -> [CookieRecord] {
    cookies.values.sorted {
      if $0.domain != $1.domain { return $0.domain < $1.domain }
      if $0.path != $1.path { return $0.path < $1.path }
      return $0.name < $1.name
    }
  }

  public func advanceSession(to generation: UInt64) throws(CookieError) {
    guard generation > account.sessionGeneration else { throw .superseded }
    account = AccountRef(id: account.id, sessionGeneration: generation)
  }
}
