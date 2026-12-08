import Foundation
public import RoostIdentity
import Synchronization

/// Per-account XChat PIN store backed by `SecretStore`.
///
/// Support contract:
/// - Writes magic-prefixed `ROOSTPIN1` envelopes using atomic commit barriers for owner-gated
///   mutations (`supportsAtomicCommitBarrier`).
/// - Reads both `ROOSTPIN1` envelopes and the shipped raw UTF-8 PIN format.
/// - No compatibility reader is retained for unpublished intermediate JSON v1 envelopes.
public actor ChatPINStore: ChatPINStoring {
  private static let pinContext = UUID(uuidString: "00000000-0000-4000-8000-00000000C4A7")!
  /// Disjoint from all valid legacy PIN bytes because `ChatPINValidation` forbids NUL/control bytes.
  private static let envelopeMagic = Data("\u{0000}ROOSTPIN1\u{0000}".utf8)

  private struct GateState {
    var gated = false
    var lastRevision: UInt64 = 0
    var activeGenerations: [AccountID: UInt64] = [:]
    var lastKnownGenerations: [AccountID: UInt64] = [:]
    var retiredGenerations: [AccountID: UInt64] = [:]
    var removing: Set<AccountID> = []
  }

  private let store: any SecretStore
  private let gate = Mutex(GateState())
  private var lockedAccounts: Set<AccountID> = []
  private var accountWaiters: [AccountID: [CheckedContinuation<Void, Never>]] = [:]

  public init(
    store: any SecretStore = KeychainStore(
      service: KeychainStore.chatPINService, accessibility: .foreground)
  ) {
    self.store = store
  }

  /// Serializes all physical `SecretStore` mutations for one account so an in-flight `save`,
  /// conditional `clear`, generation rotation, or `drainAndClear` can never interleave across the
  /// `read` -> `replace` actor hop.
  private func withAccountLock<Value>(
    _ account: AccountID, _ operation: () async throws -> Value
  ) async throws -> Value {
    while lockedAccounts.contains(account) {
      await withCheckedContinuation { continuation in
        accountWaiters[account, default: []].append(continuation)
      }
    }
    lockedAccounts.insert(account)
    defer {
      lockedAccounts.remove(account)
      if var waiters = accountWaiters[account], !waiters.isEmpty {
        let next = waiters.removeFirst()
        if waiters.isEmpty {
          accountWaiters.removeValue(forKey: account)
        } else {
          accountWaiters[account] = waiters
        }
        next.resume()
      }
    }
    return try await operation()
  }

  /// Synchronizes the live account session generations permitted to mutate saved PINs.
  /// Monotonic in `revision` so stale or out-of-order snapshots can never reopen an older
  /// generation or an account currently being removed.
  public nonisolated func synchronize(_ owners: Set<AccountRef>, revision: UInt64) {
    gate.withLock { state in
      guard revision >= state.lastRevision else { return }
      state.lastRevision = revision
      state.gated = true
      var next: [AccountID: UInt64] = [:]
      for ref in owners {
        next[ref.id] = max(next[ref.id] ?? 0, ref.sessionGeneration)
      }
      for (account, prevGen) in state.activeGenerations {
        if let nextGen = next[account] {
          if nextGen > prevGen {
            state.retiredGenerations[account] = max(state.retiredGenerations[account] ?? 0, prevGen)
          }
        } else {
          state.retiredGenerations[account] = max(state.retiredGenerations[account] ?? 0, prevGen)
        }
      }
      var accepted: [AccountID: UInt64] = [:]
      for (account, gen) in next {
        let retired = state.retiredGenerations[account] ?? 0
        guard gen > retired else { continue }
        accepted[account] = gen
        state.lastKnownGenerations[account] = max(state.lastKnownGenerations[account] ?? 0, gen)
        state.removing.remove(account)
      }
      state.activeGenerations = accepted
    }
  }

  /// Immediately revokes PIN write/clear admission for `account` before removal cleanup runs.
  public nonisolated func beginRemoval(_ account: AccountID) {
    gate.withLock { state in
      state.gated = true
      state.removing.insert(account)
      let current = state.activeGenerations.removeValue(forKey: account) ?? 0
      let lastKnown = state.lastKnownGenerations[account] ?? 0
      let ceiling = max(current, lastKnown)
      if ceiling > 0 {
        state.retiredGenerations[account] = max(state.retiredGenerations[account] ?? 0, ceiling)
      }
    }
  }

  /// Revokes admission, waits for any in-flight physical Keychain write on `account` to finish,
  /// and then atomically clears the stored PIN slot.
  public func drainAndClear(_ account: AccountID) async throws {
    beginRemoval(account)
    try await clear(account)
  }

  private nonisolated func validateOwnerLocked(_ owner: AccountRef, state: inout GateState) throws {
    guard !state.removing.contains(owner.id) else {
      throw OwnershipError.superseded
    }
    let retired = state.retiredGenerations[owner.id] ?? 0
    guard owner.sessionGeneration > retired else {
      throw OwnershipError.superseded
    }
    if state.gated {
      guard state.activeGenerations[owner.id] == owner.sessionGeneration else {
        throw OwnershipError.superseded
      }
    } else {
      let observed = state.activeGenerations[owner.id] ?? 0
      guard owner.sessionGeneration >= observed else {
        throw OwnershipError.superseded
      }
      if owner.sessionGeneration > observed {
        if observed > 0 {
          state.retiredGenerations[owner.id] = max(retired, observed)
        }
        state.activeGenerations[owner.id] = owner.sessionGeneration
      }
    }
  }

  private nonisolated func validateOwner(_ owner: AccountRef) throws {
    try gate.withLock { state in
      try validateOwnerLocked(owner, state: &state)
    }
  }

  private nonisolated func withAuthorizedCommit<Value>(
    _ owner: AccountRef, _ operation: () throws -> Value
  ) throws -> Value {
    try gate.withLock { state in
      try validateOwnerLocked(owner, state: &state)
      return try operation()
    }
  }

  private struct StoredPINEnvelope: Codable, Equatable {
    let version: Int
    let pin: String
    let sessionGeneration: UInt64
  }

  public static func validate(_ pin: String) throws(ChatPINError) -> String {
    try ChatPINValidation.validate(pin)
  }

  private enum DecodedSlot {
    case empty
    case legacy(String)
    case envelope(StoredPINEnvelope)
  }

  private static func encodeEnvelope(_ envelope: StoredPINEnvelope) throws -> Data {
    var payload = envelopeMagic
    payload.append(try JSONEncoder().encode(envelope))
    return payload
  }

  private func decodeSlot(_ data: Data?) throws -> DecodedSlot {
    guard let data else { return .empty }
    if data.starts(with: Self.envelopeMagic) {
      let json = data.dropFirst(Self.envelopeMagic.count)
      guard let envelope = try? JSONDecoder().decode(StoredPINEnvelope.self, from: Data(json)),
        envelope.version == 1,
        let validatedPIN = try? Self.validate(envelope.pin), validatedPIN == envelope.pin
      else { throw ChatPINError.corrupt }
      return .envelope(envelope)
    }
    // Valid raw UTF-8 PINs from shipped builds (including JSON-shaped strings starting with `{`)
    // decode verbatim.
    if let decoded = String(data: data, encoding: .utf8),
      let validated = try? Self.validate(decoded), validated == decoded
    {
      return .legacy(validated)
    }
    throw ChatPINError.corrupt
  }

  private func activePIN(from slot: DecodedSlot, for account: AccountID) -> String? {
    let isRemoved = gate.withLock { $0.removing.contains(account) }
    if isRemoved { return nil }
    switch slot {
    case .empty:
      return nil
    case .legacy(let pin):
      return pin
    case .envelope(let envelope):
      return envelope.pin
    }
  }

  public func read(_ account: AccountID) async throws -> String? {
    try await withAccountLock(account) {
      let key = secretKey(account)
      let data = try await store.read(key)
      let slot = try decodeSlot(data)
      return activePIN(from: slot, for: account)
    }
  }

  public func save(_ pin: String, for account: AccountID) async throws {
    try await withAccountLock(account) {
      let isGated = gate.withLock { $0.gated }
      if isGated { throw OwnershipError.superseded }
      let validated = try Self.validate(pin)
      let key = secretKey(account)
      // Wrap with `envelopeMagic` so every valid PIN accepted by `ChatPINValidation` (including
      // JSON-shaped strings starting with `{`) round-trips verbatim without format ambiguity.
      let payload = try Self.encodeEnvelope(
        StoredPINEnvelope(version: 1, pin: validated, sessionGeneration: 0))
      for _ in 0..<3 {
        let existing = try await store.read(key)
        do {
          try await store.replace(key, expected: existing, value: payload)
          return
        } catch SecretStoreError.changed { continue }
      }
      throw SecretStoreError.changed
    }
  }

  /// Generation-gated atomic PIN save: requires a `SecretStore` implementing
  /// `supportsAtomicCommitBarrier` (such as production `KeychainStore` and
  /// `SyntheticChatSecretStore`) so ownership validation and the physical CAS mutation execute
  /// inside a single `gate` critical section. Non-atomic stores fail immediately with
  /// `SecretStoreError.atomicCommitUnsupported` before touching the slot.
  public func save(_ pin: String, for owner: AccountRef) async throws {
    let validated = try Self.validate(pin)
    guard store.supportsAtomicCommitBarrier else {
      throw SecretStoreError.atomicCommitUnsupported
    }
    try validateOwner(owner)
    try await withAccountLock(owner.id) {
      try validateOwner(owner)
      let key = secretKey(owner.id)
      let existing = try await store.read(key)
      try validateOwner(owner)
      let committed = try Self.encodeEnvelope(
        StoredPINEnvelope(version: 1, pin: validated, sessionGeneration: owner.sessionGeneration))
      do {
        try await store.replace(key, expected: existing, value: committed) { perform in
          try self.withAuthorizedCommit(owner, perform)
        }
      } catch SecretStoreError.changed {
        try validateOwner(owner)
        throw SecretStoreError.changed
      }
    }
  }

  public func clear(_ account: AccountID) async throws {
    try await withAccountLock(account) {
      let key = secretKey(account)
      for _ in 0..<3 {
        guard let existing = try await store.read(key) else { return }
        do {
          try await store.replace(key, expected: existing, value: nil)
          return
        } catch SecretStoreError.changed { continue }
      }
      throw SecretStoreError.changed
    }
  }

  /// Atomically deletes the saved PIN only if the stored value still equals `expectedPIN`,
  /// preventing a delayed `invalidPIN` from an older session from wiping a newer session's PIN.
  public func clear(_ account: AccountID, ifMatching expectedPIN: String) async throws {
    let validated = try Self.validate(expectedPIN)
    try await withAccountLock(account) {
      let key = secretKey(account)
      guard let current = try await store.read(key) else { return }
      guard let slot = try? decodeSlot(current),
        activePIN(from: slot, for: account) == validated
      else { return }
      do {
        try await store.replace(key, expected: current, value: nil)
      } catch SecretStoreError.changed {
        return
      }
    }
  }

  /// Generation-gated conditional clear: requires `supportsAtomicCommitBarrier` so ownership
  /// validation and physical deletion execute atomically under `gate`, preventing a superseded
  /// session from ever deleting a newer session's PIN.
  public func clear(for owner: AccountRef, ifMatching expectedPIN: String) async throws {
    let validated = try Self.validate(expectedPIN)
    guard store.supportsAtomicCommitBarrier else {
      throw SecretStoreError.atomicCommitUnsupported
    }
    try validateOwner(owner)
    try await withAccountLock(owner.id) {
      try validateOwner(owner)
      let key = secretKey(owner.id)
      guard let current = try await store.read(key) else { return }
      guard let slot = try? decodeSlot(current),
        activePIN(from: slot, for: owner.id) == validated
      else { return }
      try validateOwner(owner)
      do {
        try await store.replace(key, expected: current, value: nil) { perform in
          try self.withAuthorizedCommit(owner, perform)
        }
      } catch SecretStoreError.changed {
        return
      }
    }
  }

  /// Atomically deletes the saved PIN only if the currently stored bytes are still corrupt.
  public func clearIfCorrupt(_ account: AccountID) async throws {
    try await withAccountLock(account) {
      let key = secretKey(account)
      guard let existing = try await store.read(key) else { return }
      if (try? decodeSlot(existing)) != nil { return }
      do {
        try await store.replace(key, expected: existing, value: nil)
      } catch SecretStoreError.changed {
        return
      }
    }
  }

  /// Generation-gated corrupt clear: requires `supportsAtomicCommitBarrier` so ownership
  /// validation and physical deletion execute atomically under `gate`.
  public func clearIfCorrupt(for owner: AccountRef) async throws {
    guard store.supportsAtomicCommitBarrier else {
      throw SecretStoreError.atomicCommitUnsupported
    }
    try validateOwner(owner)
    try await withAccountLock(owner.id) {
      try validateOwner(owner)
      let key = secretKey(owner.id)
      guard let existing = try await store.read(key) else { return }
      if (try? decodeSlot(existing)) != nil { return }
      try validateOwner(owner)
      do {
        try await store.replace(key, expected: existing, value: nil) { perform in
          try self.withAuthorizedCommit(owner, perform)
        }
      } catch SecretStoreError.changed {
        return
      }
    }
  }

  /// Deletes stored PINs for accounts removed from `previous`.
  public func retainAccounts(_ known: Set<AccountID>, previous: Set<AccountID>) async {
    for removed in previous.subtracting(known) {
      try? await clear(removed)
    }
  }

  private func secretKey(_ account: AccountID) -> SecretKey {
    SecretKey(
      account: account, audience: .xchat, mode: .bearerToken, contextID: Self.pinContext)
  }
}
