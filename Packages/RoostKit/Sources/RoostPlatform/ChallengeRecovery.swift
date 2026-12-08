public import Foundation
public import RoostCredentials
public import RoostDomain
public import RoostIdentity
public import RoostNetworking

/// The verification bridge ended without completion; the request is not retried.
public nonisolated struct ChallengeFailure: Error, Sendable, Equatable {
  public let outcome: ChallengeOutcome
  public init(outcome: ChallengeOutcome) { self.outcome = outcome }
}

/// Tracks main-frame responses in the human verification window. An account-confirmation
/// document is a successful HTTP response but remains a checkpoint; only returning to X's
/// home route permits one native retry. Login pages and foreign origins never clear it.
public nonisolated struct ChallengeNavigation: Sendable {
  private let origin: NetworkOrigin?
  private let detection: ChallengeDetection
  public private(set) var confirmsAccount: Bool

  public init(page: URL, detection: ChallengeDetection = .cloudflare) {
    origin = try? NetworkOrigin(page)
    self.detection = detection
    confirmsAccount = Self.isAccountCheckpoint(page)
  }

  public mutating func accepts(_ response: NetworkResponse) -> Bool {
    guard let origin, (try? NetworkOrigin(response.url)) == origin else { return false }
    if Self.isAccountCheckpoint(response.url) {
      confirmsAccount = true
      return false
    }
    guard !detection.matches(response), (200..<300).contains(response.status) else { return false }
    if confirmsAccount {
      return URLComponents(url: response.url, resolvingAgainstBaseURL: false)?.percentEncodedPath
        == "/home"
    }
    // A Cloudflare window may land on X's account checkpoint even when it started at the root.
    // A login page is not proof that either verification or authentication has completed.
    return !["/login", "/i/flow/login"].contains(response.url.path)
  }

  private static func isAccountCheckpoint(_ url: URL) -> Bool {
    (try? ChallengeCoordinator.page(for: url))?.path == "/account/access"
  }
}

/// Runs a request and, if it was challenged, waits only for the account's verification bridge.
/// A completed bridge allows exactly one more attempt; a second challenge is returned as is.
public nonisolated func performWithChallengeRecovery<Value: Sendable>(
  coordinator: ChallengeCoordinator, account: AccountRef,
  _ operation: () async throws -> Value
) async throws -> Value {
  do { return try await operation() } catch RequestFailure.challenged(let signal) {
    let outcome = try await coordinator.resolve(account: account, challenged: signal.url)
    guard outcome == .completed else { throw ChallengeFailure(outcome: outcome) }
    return try await operation()
  }
}

/// Cookies a verification page may hand to the account jar. Everything else in the web context,
/// including older auth_token / ct0 values, stays out of the jar.
public nonisolated struct ChallengeClearance: Sendable {
  public let names: Set<String>
  public init(names: Set<String>) { self.names = names }
  /// Cloudflare documents `cf_clearance` as the proof that a challenge was passed.
  public static let cloudflare = ChallengeClearance(names: ["cf_clearance"])

  public func cookies(_ all: [CookieRecord], for page: URL) -> [CookieRecord] {
    guard let host = page.host?.lowercased() else { return [] }
    return all.filter { cookie in
      names.contains(cookie.name)
        && (host == cookie.domain || (!cookie.hostOnly && host.hasSuffix("." + cookie.domain)))
    }
  }
}

extension AccountService {
  /// The isolated WebKit context the account signed in with; verification reuses its storage.
  public func webContext(for owner: AccountRef) -> UUID? {
    guard
      current?.accounts.contains(where: { $0.reference == owner && $0.status == .ready }) == true
    else { return nil }
    return sessions[owner.id]?.contextID
  }

  /// Saves the clearance cookies from a finished verification page through the same versioned
  /// Keychain commit as response rotations. A page from a replaced session cannot write.
  public func importChallengeCookies(
    _ cookies: [CookieRecord], page: URL, owner: AccountRef,
    clearance: ChallengeClearance = .cloudflare
  ) async throws {
    let accepted = clearance.cookies(cookies, for: page)
    // Account confirmation can finish without a new clearance Cookie. It must still validate
    // the captured owner before completing the bridge.
    let request = try await beginRequest(owner: owner)
    do {
      if !accepted.isEmpty { try await commitCookies(accepted, from: page, request: request) }
      await finishRequest(request)
    } catch {
      await finishRequest(request)
      throw error
    }
  }
}
