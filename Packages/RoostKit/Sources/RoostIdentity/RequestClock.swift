import Foundation
import Synchronization

/// Shared monotonic credential-revision authority updated synchronously by `AccountService` on
/// every rotation, login, or jar-ahead recovery, and checked synchronously inside `TimelineStore`
/// and `TimelineFileCache` commit points so stale deliveries cannot slip across actor hops or
/// multiple `ReadingEnvironment` instances.
public final class CredentialRevisionAuthority: Sendable {
  private struct Entry: Sendable {
    var sessionGeneration: UInt64
    var revision: UInt64
  }
  private final class AccountPublishLock: Sendable {
    let mutex = Mutex<Void>(())
  }

  private struct State: Sendable {
    var entries: [AccountID: Entry] = [:]
    var knownAccounts: Set<AccountID> = []
    var retiredGenerations: [AccountID: UInt64] = [:]
    var removedAccounts: Set<AccountID> = []
    var removalEpochs: [AccountID: UInt64] = [:]
    var inFlightPublishes: [AccountID: Int] = [:]
    var publishDrainWaiters: [AccountID: [CheckedContinuation<Void, Never>]] = [:]
    /// Locks by partition digest; `accountLocks` resolves an account to the same lock without
    /// hashing its identity again on every publish.
    var publishLocks: [String: AccountPublishLock] = [:]
    var accountLocks: [AccountID: AccountPublishLock] = [:]
  }
  private let state = Mutex(State())

  private static func partitionKey(for account: AccountID) -> String {
    (try? Data.sortedJSON(account).sha256Hex) ?? account.storageKey
  }

  private func publishLock(for account: AccountID) -> AccountPublishLock {
    if let lock = state.withLock({ $0.accountLocks[account] }) { return lock }
    let key = Self.partitionKey(for: account)
    return state.withLock { s in
      if let existing = s.accountLocks[account] { return existing }
      let lock = s.publishLocks[key] ?? AccountPublishLock()
      s.publishLocks[key] = lock
      s.accountLocks[account] = lock
      return lock
    }
  }

  private func publishLock(forKey key: String) -> AccountPublishLock {
    state.withLock { s in
      if let existing = s.publishLocks[key] { return existing }
      let created = AccountPublishLock()
      s.publishLocks[key] = created
      return created
    }
  }

  public init() {}

  public func record(_ credential: CredentialRef) {
    record(account: credential.account, revision: credential.revision)
  }

  public func record(account: AccountRef, revision: UInt64) {
    state.withLock { s in
      s.knownAccounts.insert(account.id)
      let retired = s.retiredGenerations[account.id] ?? 0
      guard account.sessionGeneration > retired else { return }
      s.removedAccounts.remove(account.id)
      if let existing = s.entries[account.id] {
        if account.sessionGeneration > existing.sessionGeneration {
          s.retiredGenerations[account.id] = max(retired, existing.sessionGeneration)
          s.entries[account.id] = Entry(
            sessionGeneration: account.sessionGeneration, revision: revision)
        } else if account.sessionGeneration == existing.sessionGeneration {
          s.entries[account.id] = Entry(
            sessionGeneration: existing.sessionGeneration,
            revision: max(existing.revision, revision))
        }
      } else {
        s.entries[account.id] = Entry(
          sessionGeneration: account.sessionGeneration, revision: revision)
      }
    }
  }

  /// Synchronizes an account's active session generation from an authoritative `SessionSnapshot`
  /// (e.g. when switching the main window away or closing the last secondary window advances the
  /// departed account's generation), preserving any higher same-generation credential revision.
  public func advanceGeneration(_ account: AccountRef) {
    state.withLock { s in
      s.knownAccounts.insert(account.id)
      let retired = s.retiredGenerations[account.id] ?? 0
      guard account.sessionGeneration > retired else { return }
      s.removedAccounts.remove(account.id)
      if let existing = s.entries[account.id] {
        if account.sessionGeneration > existing.sessionGeneration {
          s.retiredGenerations[account.id] = max(retired, existing.sessionGeneration)
          s.entries[account.id] = Entry(
            sessionGeneration: account.sessionGeneration, revision: 1)
        }
      } else {
        s.entries[account.id] = Entry(
          sessionGeneration: account.sessionGeneration, revision: 1)
      }
    }
  }

  public func removeAccount(_ account: AccountID) {
    state.withLock { s in
      s.knownAccounts.insert(account)
      if let existing = s.entries.removeValue(forKey: account) {
        s.retiredGenerations[account] = max(
          s.retiredGenerations[account] ?? 0, existing.sessionGeneration)
      }
      s.removedAccounts.insert(account)
      s.removalEpochs[account, default: 0] += 1
    }
  }

  /// Monotonically increments on every authoritative account removal so warm caches can
  /// invalidate removed accounts' in-memory LRU/overlay/viewport state immediately upon re-login
  /// without evicting normal window-switch caches.
  public func removalEpoch(for account: AccountID) -> UInt64 {
    state.withLock { $0.removalEpochs[account] ?? 0 }
  }

  /// Reports whether `account` currently has a live, non-removed session in the authority.
  public func hasActiveAccount(_ account: AccountID) -> Bool {
    state.withLock { s in
      s.entries[account] != nil && !s.removedAccounts.contains(account)
    }
  }

  /// Snapshot of all currently live, non-removed account IDs in the authority.
  public func activeAccountIDs() -> Set<AccountID> {
    state.withLock { s in
      Set(s.entries.keys).subtracting(s.removedAccounts)
    }
  }

  /// Runs `operation` under the per-partition publish lock without holding the global authority
  /// `state` mutex, serializing corrupt-file cleanup with concurrent publishes to the same
  /// partition even when corrupt bytes cannot be decoded to an `AccountID`.
  public func withPartitionPublishLock<Value>(
    partitionDigest: String,
    _ operation: () throws -> Value
  ) throws -> Value {
    let lock = publishLock(forKey: partitionDigest)
    return try lock.mutex.withLock { _ in try operation() }
  }

  /// Atomically runs `operation` ONLY IF `account` is currently NOT active in this authority
  /// (removed or never registered), serialized against `account`'s per-account publish lock
  /// without holding the global `state` mutex across disk I/O so other active accounts are never
  /// blocked.
  @discardableResult
  public func withInactiveAccountDiskCleanup<Value>(
    account: AccountID,
    _ operation: () throws -> Value
  ) throws -> Value? {
    let lock = publishLock(for: account)
    return try lock.mutex.withLock { _ in
      let canClean = state.withLock { s in
        (s.entries[account] == nil || s.removedAccounts.contains(account))
          && (s.inFlightPublishes[account] ?? 0) == 0
      }
      guard canClean else { return nil }
      return try operation()
    }
  }

  /// Atomically runs `operation` ONLY IF no currently active account in this authority matches
  /// `partitionDigest`, serialized against that partition's publish lock without holding the
  /// global `state` mutex across disk I/O so unrelated accounts never block on cleanup.
  @discardableResult
  public func withInactivePartitionDigestCleanup(
    partitionDigest: String,
    digestOf: (AccountID) throws -> String,
    operation: () throws -> Void
  ) throws -> Bool {
    let lockKey: String? = try state.withLock { s in
      for account in s.entries.keys where !s.removedAccounts.contains(account) {
        if try digestOf(account) == partitionDigest { return nil }
      }
      for account in s.knownAccounts {
        if try digestOf(account) == partitionDigest {
          return Self.partitionKey(for: account)
        }
      }
      return partitionDigest
    }
    guard let lockKey else { return false }
    let lock = publishLock(forKey: lockKey)
    return try lock.mutex.withLock { _ in
      let canClean = try state.withLock { s -> Bool in
        for account in s.entries.keys where !s.removedAccounts.contains(account) {
          if try digestOf(account) == partitionDigest { return false }
        }
        for (account, count) in s.inFlightPublishes where count > 0 {
          if try digestOf(account) == partitionDigest { return false }
        }
        return true
      }
      guard canClean else { return false }
      try operation()
      return true
    }
  }

  /// Strict credential + session-generation currency check (no zero wildcard).
  public func isCurrent(account: AccountRef, revision: UInt64) -> Bool {
    state.withLock { s in
      Self.isCurrentLocked(s, account: account, revision: revision, checkCredentialRevision: true)
    }
  }

  /// Session-generation and removal check for local non-credential cache operations (e.g.
  /// viewports, local confirmed overlays, and ordinary page cache writes).
  public func isSessionCurrent(account: AccountRef) -> Bool {
    state.withLock { s in
      Self.isCurrentLocked(s, account: account, revision: 0, checkCredentialRevision: false)
    }
  }

  /// Linearizes synchronous disk publishes per account across all cache instances while enforcing
  /// strict credential + session currency and participating in removal draining.
  public func withAuthorizedPublish<Value>(
    account: AccountRef, revision: UInt64, _ publish: () throws -> Value
  ) throws -> Value {
    try performAuthorizedPublish(
      account: account, revision: revision, checkCredentialRevision: true, publish)
  }

  /// Linearizes synchronous local disk publishes per account while enforcing session-generation
  /// and removal currency and participating in removal draining.
  public func withAuthorizedSessionPublish<Value>(
    account: AccountRef, _ publish: () throws -> Value
  ) throws -> Value {
    try performAuthorizedPublish(
      account: account, revision: 0, checkCredentialRevision: false, publish)
  }

  private func performAuthorizedPublish<Value>(
    account: AccountRef, revision: UInt64, checkCredentialRevision: Bool,
    _ publish: () throws -> Value
  ) throws -> Value {
    let lock = publishLock(for: account.id)
    return try lock.mutex.withLock { _ in
      try state.withLock { s in
        s.knownAccounts.insert(account.id)
        guard
          Self.isCurrentLocked(
            s, account: account, revision: revision,
            checkCredentialRevision: checkCredentialRevision)
        else {
          throw OwnershipError.superseded
        }
        s.inFlightPublishes[account.id, default: 0] += 1
      }
      defer {
        let waiters: [CheckedContinuation<Void, Never>] = state.withLock { s in
          let remaining = max(0, (s.inFlightPublishes[account.id] ?? 1) - 1)
          if remaining == 0 {
            s.inFlightPublishes.removeValue(forKey: account.id)
            return s.publishDrainWaiters.removeValue(forKey: account.id) ?? []
          }
          s.inFlightPublishes[account.id] = remaining
          return []
        }
        for waiter in waiters { waiter.resume() }
      }
      return try publish()
    }
  }

  /// Waits for all in-flight authorized publishes for `account` to finish before removal wipes disk.
  public func drainActivePublishes(for account: AccountID) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let ready = state.withLock { s -> Bool in
        if (s.inFlightPublishes[account] ?? 0) == 0 { return true }
        s.publishDrainWaiters[account, default: []].append(continuation)
        return false
      }
      if ready { continuation.resume() }
    }
  }

  private static func isCurrentLocked(
    _ s: State, account: AccountRef, revision: UInt64, checkCredentialRevision: Bool
  ) -> Bool {
    guard !s.removedAccounts.contains(account.id) else { return false }
    let retired = s.retiredGenerations[account.id] ?? 0
    guard account.sessionGeneration > retired else { return false }
    guard let existing = s.entries[account.id] else { return true }
    if account.sessionGeneration < existing.sessionGeneration { return false }
    if account.sessionGeneration > existing.sessionGeneration { return true }
    if !checkCredentialRevision { return true }
    return revision >= existing.revision
  }
}

public protocol RequestClock: Sendable {
  func now() async -> Duration
  func sleep(for duration: Duration) async throws
}

public struct MonotonicRequestClock: RequestClock {
  private let clock = ContinuousClock()
  private let origin = ContinuousClock.now
  public init() {}
  public func now() -> Duration { origin.duration(to: clock.now) }
  public func sleep(for duration: Duration) async throws { try await clock.sleep(for: duration) }
}

/// Marker protocols allowing application-level error classifiers to recognize contract
/// unavailability and wire decoding failures without importing `RoostContracts` or `RoostProtocol`.
public protocol TimelineUnavailableError: Error {}
public protocol TimelineDecodingError: Error {}

public enum ChatPINError: Error, Sendable, Equatable {
  case invalidPIN
  case corrupt
}

public enum ChatPINValidation {
  public static func validate(_ pin: String) throws(ChatPINError) -> String {
    let trimmed = pin.trimmingCharacters(in: .whitespacesAndNewlines)
    guard (4...64).contains(trimmed.utf8.count),
      !trimmed.unicodeScalars.contains(where: {
        CharacterSet.whitespacesAndNewlines.contains($0)
          || CharacterSet.controlCharacters.contains($0)
      })
    else { throw .invalidPIN }
    return trimmed
  }
}

public protocol ChatPINStoring: Sendable {
  func read(_ account: AccountID) async throws -> String?
  func save(_ pin: String, for account: AccountID) async throws
  func save(_ pin: String, for owner: AccountRef) async throws
  func clear(_ account: AccountID) async throws
  func clear(_ account: AccountID, ifMatching expectedPIN: String) async throws
  func clear(for owner: AccountRef, ifMatching expectedPIN: String) async throws
  func clearIfCorrupt(_ account: AccountID) async throws
  func clearIfCorrupt(for owner: AccountRef) async throws
  func retainAccounts(_ known: Set<AccountID>, previous: Set<AccountID>) async
}

extension ChatPINStoring {
  public func clear(_ account: AccountID, ifMatching expectedPIN: String) async throws {
    if try await read(account) == expectedPIN {
      try await clear(account)
    }
  }

  public func clearIfCorrupt(_ account: AccountID) async throws {
    do {
      _ = try await read(account)
    } catch is ChatPINError {
      try await clear(account)
    }
  }
}
