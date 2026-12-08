public import Foundation
public import RoostIdentity

public struct StoredCredential: Sendable, Codable, Equatable, CustomStringConvertible {
  public let key: SecretKey
  public let version: CredentialVersion
  public var revision: UInt64 { version.revision }
  public let payload: Data
  public var description: String { "StoredCredential([redacted])" }
}

public enum CredentialRead: Sendable, Equatable {
  case missing, corrupt
  case available(StoredCredential)
}

/// Versioned wrapper over `SecretStore` using compare-and-swap on raw persisted bytes.
/// Keeps credential secrets strictly in Keychain (never in SwiftData, drafts, caches or settings)
/// and surfaces malformed records as `.corrupt` rather than silently overwriting them as empty.
public actor CredentialVault {
  private let store: any SecretStore

  public init(store: any SecretStore) { self.store = store }

  public func load(_ key: SecretKey) async throws -> CredentialRead {
    guard let data = try await store.read(key) else { return .missing }
    guard let record = try? JSONDecoder().decode(StoredCredential.self, from: data),
      record.key == key, record.revision > 0
    else { return .corrupt }
    return .available(record)
  }

  @discardableResult
  public func save(_ payload: Data, for key: SecretKey, expectedVersion: CredentialVersion?)
    async throws
    -> StoredCredential
  {
    let previousData = try await store.read(key)
    let revision: UInt64
    let incarnation: UUID
    if let previousData {
      guard let previous = try? JSONDecoder().decode(StoredCredential.self, from: previousData),
        previous.key == key, previous.revision > 0
      else { throw SecretStoreError.corrupt }
      guard previous.version == expectedVersion else { throw SecretStoreError.changed }
      guard previous.revision < UInt64.max else { throw SecretStoreError.revisionExhausted }
      revision = previous.revision + 1
      incarnation = previous.version.incarnation
    } else {
      guard expectedVersion == nil else { throw SecretStoreError.changed }
      revision = 1
      incarnation = UUID()
    }
    let record = StoredCredential(
      key: key, version: CredentialVersion(incarnation: incarnation, revision: revision),
      payload: payload)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    try Task.checkCancellation()
    // Compare the original bytes, not a re-encoding. Concurrent saves cannot overwrite each other.
    try await store.replace(key, expected: previousData, value: encoder.encode(record))
    return record
  }

  public func remove(_ key: SecretKey, expectedVersion: CredentialVersion) async throws {
    guard let data = try await store.read(key) else { return }
    guard let record = try? JSONDecoder().decode(StoredCredential.self, from: data),
      record.key == key
    else { throw SecretStoreError.corrupt }
    guard record.version == expectedVersion else { throw SecretStoreError.changed }
    try Task.checkCancellation()
    try await store.replace(key, expected: data, value: nil)
  }

  /// Cleanup is limited to an explicitly identified login slot, including malformed records.
  public func discardLoginSlot(_ key: SecretKey) async throws {
    guard key.contextID != nil else { throw SecretStoreError.changed }
    let data = try await store.read(key)
    try Task.checkCancellation()
    try await store.replace(key, expected: data, value: nil)
  }
}
