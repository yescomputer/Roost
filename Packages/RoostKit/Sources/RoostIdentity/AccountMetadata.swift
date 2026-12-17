public import Foundation

public struct CredentialVersion: Sendable, Codable, Equatable {
  public let incarnation: UUID
  public let revision: UInt64

  public init(incarnation: UUID, revision: UInt64) {
    self.incarnation = incarnation
    self.revision = revision
  }
}

public struct AccountMetadata: Sendable, Codable, Equatable {
  public let registration: AccountRegistration
  public let credential: CredentialRef
  public let vaultVersion: CredentialVersion
  public let revision: UUID
  public let pendingRemoval: Bool

  public init(
    registration: AccountRegistration, credential: CredentialRef,
    vaultVersion: CredentialVersion, revision: UUID = UUID(), pendingRemoval: Bool = false
  ) {
    self.registration = registration
    self.credential = credential
    self.vaultVersion = vaultVersion
    self.revision = revision
    self.pendingRemoval = pendingRemoval
  }
}

public struct InvalidStoredAccount: Sendable, Equatable {
  public let recordID: UUID
  public let account: AccountID?
  public let contextID: UUID
  public let revision: UUID

  public init(recordID: UUID, account: AccountID?, contextID: UUID, revision: UUID) {
    self.recordID = recordID
    self.account = account
    self.contextID = contextID
    self.revision = revision
  }
}

public struct AccountRemovalPlan: Sendable {
  public let account: AccountID
  public let contextID: UUID
  public let revision: UUID
  public let generation: UInt64

  public init(account: AccountID, contextID: UUID, revision: UUID, generation: UInt64 = 0) {
    self.account = account
    self.contextID = contextID
    self.revision = revision
    self.generation = generation
  }
}

public struct AccountLoadBatch: Sendable {
  public let accounts: [AccountMetadata]
  public let invalid: [InvalidStoredAccount]

  public init(accounts: [AccountMetadata], invalid: [InvalidStoredAccount]) {
    self.accounts = accounts
    self.invalid = invalid
  }
}

public enum LoginCommitPhase: String, Sendable, Codable { case prepared, installed, committed }

public struct PendingLoginCommit: Sendable {
  public let account: AccountID
  public let contextID: UUID
  public let previousContextID: UUID?
  public let phase: LoginCommitPhase

  public init(
    account: AccountID, contextID: UUID, previousContextID: UUID?, phase: LoginCommitPhase
  ) {
    self.account = account
    self.contextID = contextID
    self.previousContextID = previousContextID
    self.phase = phase
  }
}

extension AccountID {
  public var storageKey: String { "\(provider.rawValue).\(userID.utf8.count):\(userID)" }

  public init?(storageKey: String) {
    guard let dot = storageKey.firstIndex(of: "."),
      let provider = Provider(rawValue: String(storageKey[..<dot])),
      let colon = storageKey[storageKey.index(after: dot)...].firstIndex(of: ":")
    else { return nil }
    let value = String(storageKey[storageKey.index(after: colon)...])
    guard !value.isEmpty else { return nil }
    let account = AccountID(provider: provider, userID: value)
    guard account.storageKey == storageKey else { return nil }
    self = account
  }
}

public struct AccountRegistration: Sendable, Codable, Equatable {
  public let id: AccountID
  public let loginContextID: UUID
  public var displayName: String?
  public var username: String?

  public init(
    id: AccountID, loginContextID: UUID, displayName: String? = nil, username: String? = nil
  ) {
    self.id = id
    self.loginContextID = loginContextID
    self.displayName = displayName
    self.username = username
  }
}
