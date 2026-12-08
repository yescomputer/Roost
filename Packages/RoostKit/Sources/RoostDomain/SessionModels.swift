public import Foundation
public import RoostIdentity

public enum SessionError: Error, Sendable, Equatable {
  case notInitialized, alreadyInitialized, unknownAccount, invalidIdentity, superseded, notReady,
    generationExhausted
}

public enum SessionStatus: String, Sendable, Codable {
  case initializing, ready, recoverableInvalidSession, signingOut
}
public enum SessionDiagnostic: String, Sendable, Codable {
  case corruptCredential, corruptAccount, cleanupFailed, credentialUnavailable
}
public enum RequestScope: Sendable, Hashable { case page, background }

public struct LoginLease: Hashable, Sendable {
  public let contextID: UUID
  public let target: AccountID?
  let selectionRevision: UInt64
  let creationRevision: UInt64
}

public struct SessionRequest: Hashable, Sendable {
  public let lease: RequestLease
  public let scope: RequestScope
  public init(lease: RequestLease, scope: RequestScope) {
    self.lease = lease
    self.scope = scope
  }
}

public struct RemovalLease: Hashable, Sendable {
  public let account: AccountID
  public let id: UUID
}

public enum RemovalOutcome: Sendable, Equatable { case localRemoved(AccountID) }

public struct RestoredSession: Sendable {
  public let registration: AccountRegistration
  public let credential: CredentialRef?
  public let diagnostic: SessionDiagnostic?

  public init(
    registration: AccountRegistration, credential: CredentialRef?,
    diagnostic: SessionDiagnostic? = nil
  ) {
    self.registration = registration
    self.credential = credential
    self.diagnostic = diagnostic
  }
}

public struct AccountSessionSnapshot: Sendable, Equatable, Identifiable {
  public let registration: AccountRegistration
  public var id: AccountID { registration.id }
  public let reference: AccountRef
  public let status: SessionStatus
  public let diagnostic: SessionDiagnostic?
}

public struct SessionSnapshot: Sendable, Equatable {
  public let revision: UInt64
  public let initialized: Bool
  public let accounts: [AccountSessionSnapshot]
  public let activeAccount: AccountID?
  public let logins: [LoginLease]
  /// Accounts currently displayed in open secondary post windows on iPad.
  public let secondaryActiveAccounts: Set<AccountID>
  /// Monotonic lifecycle revision of each authoritatively completed account removal.
  /// Survives coalesced `.bufferingNewest(1)` streams even when the same ID re-logs in immediately.
  public let confirmedRemovals: [AccountID: UInt64]
  /// Monotonic epoch incremented every time the main window leaves an account, even if a
  /// secondary post window keeps that account visible or rapid switches coalesce intermediate
  /// snapshots. Ensures chat memory and decrypted UI always lock on main-window departure.
  public let chatLockEpochs: [AccountID: UInt64]

  public init(
    revision: UInt64,
    initialized: Bool,
    accounts: [AccountSessionSnapshot],
    activeAccount: AccountID?,
    logins: [LoginLease],
    secondaryActiveAccounts: Set<AccountID> = [],
    confirmedRemovals: [AccountID: UInt64] = [:],
    chatLockEpochs: [AccountID: UInt64] = [:]
  ) {
    self.revision = revision
    self.initialized = initialized
    self.accounts = accounts
    self.activeAccount = activeAccount
    self.logins = logins
    self.secondaryActiveAccounts = secondaryActiveAccounts
    self.confirmedRemovals = confirmedRemovals
    self.chatLockEpochs = chatLockEpochs
  }

  /// True when `account` is active in the main window or in any open secondary post window.
  public func isAccountVisible(_ account: AccountID) -> Bool {
    activeAccount == account || secondaryActiveAccounts.contains(account)
  }
}
