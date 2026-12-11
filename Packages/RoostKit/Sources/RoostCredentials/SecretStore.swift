public import Foundation
public import RoostIdentity
import Security

public struct SecretKey: Hashable, Sendable, Codable {
  public let account: AccountID
  public let audience: Audience
  public let mode: AuthMode
  public let contextID: UUID?

  public init(account: AccountID, audience: Audience, mode: AuthMode, contextID: UUID? = nil) {
    self.account = account
    self.audience = audience
    self.mode = mode
    self.contextID = contextID
  }

  fileprivate var keychainAccount: String {
    // Component lengths are unambiguous; no delimiter inside an opaque ID can collide.
    ([account.provider.rawValue, account.userID, audience.rawValue, mode.rawValue]
      + (contextID.map { [$0.uuidString] } ?? []))
      .map { "\($0.utf8.count):\($0)" }.joined()
  }
}

public enum SecretStoreError: Error, Sendable, Equatable {
  case system(Int32)
  case changed, corrupt, revisionExhausted, atomicCommitUnsupported
}

public protocol SecretStore: Sendable {
  func read(_ key: SecretKey) async throws -> Data?
  /// Atomic compare-and-swap within the owning store; nil value deletes this exact item only.
  func replace(_ key: SecretKey, expected: Data?, value: Data?) async throws
  /// Whether `replace(_:expected:value:commitBarrier:)` executes the physical CAS mutation
  /// synchronously inside `commitBarrier` with zero suspension between ownership validation and
  /// durable commit.
  var supportsAtomicCommitBarrier: Bool { get }
  /// Executes the physical CAS mutation inside `commitBarrier` when supported so callers can
  /// linearize ownership validation and storage mutation under a single lock.
  func replace(
    _ key: SecretKey, expected: Data?, value: Data?,
    commitBarrier: @Sendable (() throws -> Void) throws -> Void
  ) async throws
}

extension SecretStore {
  public var supportsAtomicCommitBarrier: Bool { false }

  public func replace(
    _ key: SecretKey, expected: Data?, value: Data?,
    commitBarrier: @Sendable (() throws -> Void) throws -> Void
  ) async throws {
    try commitBarrier {}
    try await replace(key, expected: expected, value: value)
  }
}

public enum SecretAccessibility: Sendable { case background, foreground }

/// Non-synchronizing, device-only Keychain store (`kSecAttrSynchronizable: false`).
/// Defaults to `.background` (`AfterFirstUnlockThisDeviceOnly`); secrets that must remain
/// foreground-only (such as XChat recovery PINs) use `.foreground` (`WhenUnlockedThisDeviceOnly`).
/// Secrets never migrate to another device via backup and are removed per account without touching
/// other accounts.
public actor KeychainStore: SecretStore {
  public static let credentialsService = RoostAppIdentity.namespace + ".credentials"
  public static let chatPINService = RoostAppIdentity.namespace + ".chat-pin"
  public static let translationAPIKeyService = RoostAppIdentity.namespace + ".translation-api-key"
  private let service: String
  private let accessGroup: String?
  private let accessibility: SecretAccessibility

  public init(
    service: String = KeychainStore.credentialsService, accessGroup: String? = nil,
    accessibility: SecretAccessibility = .background
  ) {
    self.service = service
    self.accessGroup = accessGroup
    self.accessibility = accessibility
  }

  private func query(_ key: SecretKey) -> [String: Any] {
    var result: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: key.keychainAccount,
      kSecAttrSynchronizable as String: false,
    ]
    if let accessGroup { result[kSecAttrAccessGroup as String] = accessGroup }
    #if os(macOS)
      result[kSecUseDataProtectionKeychain as String] = true
    #endif
    return result
  }

  private func previousServiceQuery(for query: [String: Any]) -> [String: Any]? {
    var previous = query
    switch service {
    case Self.credentialsService:
      previous[kSecAttrService as String] = "dev.roost.Roost.credentials"
    case Self.chatPINService: previous[kSecAttrService as String] = "dev.roost.Roost.chat-pin"
    default: return nil
    }
    return previous
  }

  private func readItem(_ query: [String: Any]) throws -> Data? {
    var request = query
    request[kSecReturnData as String] = true
    request[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = unsafe SecItemCopyMatching(request as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess else { throw SecretStoreError.system(status) }
    guard let data = result as? Data else { throw SecretStoreError.corrupt }
    return data
  }

  public func read(_ key: SecretKey) throws -> Data? {
    let current = query(key)
    if let data = try readItem(current) { return data }
    guard let previous = previousServiceQuery(for: current) else { return nil }
    // Rename the exact accessible item in place, preserving its protection and stored bytes.
    let status = SecItemUpdate(
      previous as CFDictionary, [kSecAttrService as String: service] as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound || status == errSecDuplicateItem
    else { throw SecretStoreError.system(status) }
    // Another store may have completed the same rename since the first read.
    return try readItem(current)
  }

  private func deleteItem(_ query: [String: Any]) throws {
    let status = SecItemDelete(query as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw SecretStoreError.system(status)
    }
  }

  public nonisolated var supportsAtomicCommitBarrier: Bool { true }

  public func replace(_ key: SecretKey, expected: Data?, value: Data?) throws {
    try replace(key, expected: expected, value: value) { perform in try perform() }
  }

  public func replace(
    _ key: SecretKey, expected: Data?, value: Data?,
    commitBarrier: @Sendable (() throws -> Void) throws -> Void
  ) throws {
    try Task.checkCancellation()
    try commitBarrier {
      // No suspension between ownership validation, compare, and mutation.
      guard try read(key) == expected else { throw SecretStoreError.changed }
      let request = query(key)
      guard let value else {
        // If both names exist, an interrupted removal must never expose the older secret.
        if let previous = previousServiceQuery(for: request) { try deleteItem(previous) }
        try deleteItem(request)
        return
      }
      let protection =
        accessibility == .background
        ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        : kSecAttrAccessibleWhenUnlockedThisDeviceOnly
      if expected != nil {
        let changes: [String: Any] = [
          kSecValueData as String: value, kSecAttrAccessible as String: protection,
        ]
        let status = SecItemUpdate(request as CFDictionary, changes as CFDictionary)
        guard status == errSecSuccess else { throw SecretStoreError.system(status) }
      } else {
        var new = request
        new[kSecValueData as String] = value
        new[kSecAttrAccessible as String] = protection
        let status = SecItemAdd(new as CFDictionary, nil)
        guard status == errSecSuccess else { throw SecretStoreError.system(status) }
      }
    }
  }
}
