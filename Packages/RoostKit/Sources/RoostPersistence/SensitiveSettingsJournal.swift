import CryptoKit
import Foundation
public import RoostDomain
public import RoostIdentity

public enum SensitiveSettingsJournalError: Error, Sendable { case locked, changed, unreadable }

/// One atomic receipt per account. First creation never overwrites an existing attempt.
/// Recovery reads the current setting; it never replays a pending POST.
public actor SensitiveSettingsJournal: SensitiveSettingsJournaling {
  public static let maximumBytes = 8192
  private let root: URL
  private let files: AtomicCacheFile
  private let fence: DurableAccountReceipts?
  private var active: [UUID: AccountID] = [:]
  public init(root: ApplicationSupportRoot, fence: DurableAccountReceipts? = nil) {
    self.root = root.url.appendingPathComponent("sensitive-media-changes-v1")
    files = AtomicCacheFile()
    self.fence = fence
  }
  init(
    root: ApplicationSupportRoot, fence: DurableAccountReceipts? = nil,
    write: @escaping AtomicCacheFile.StageWriter
  ) {
    self.root = root.url.appendingPathComponent("sensitive-media-changes-v1")
    files = AtomicCacheFile(stage: write)
    self.fence = fence
  }
  private func path(_ owner: AccountID) -> URL {
    let key = SHA256.hash(data: Data(owner.storageKey.utf8)).lowercaseHex
    return root.appendingPathComponent(key + ".json")
  }
  public func pending(owner: AccountID) throws -> SensitiveSettingsAttempt? {
    let url = path(owner)
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    let data = try Data(contentsOf: url)
    guard data.count <= 8192,
      let value = try? JSONDecoder().decode(SensitiveSettingsAttempt.self, from: data),
      value.formatVersion == 1, value.owner.id == owner,
      value.phase == .pending || value.dispatched
    else { throw SensitiveSettingsJournalError.unreadable }
    return value
  }
  public func begin(_ attempt: SensitiveSettingsAttempt) throws {
    let perform: () throws -> Void = {
      guard attempt.phase == .pending, !attempt.dispatched,
        try self.pending(owner: attempt.owner.id) == nil
      else {
        throw SensitiveSettingsJournalError.locked
      }
      try FileManager.default.createDirectory(
        at: self.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let temporary = self.root.appendingPathComponent(UUID().uuidString + ".staging")
      defer {
        if FileManager.default.fileExists(atPath: temporary.path) {
          try? FileManager.default.removeItem(at: temporary)
        }
      }
      let data = try JSONEncoder().encode(attempt)
      guard data.count <= Self.maximumBytes else { throw SensitiveSettingsJournalError.unreadable }
      if let stage = self.files.stage {
        try stage(data, temporary)
      } else {
        try AtomicCacheFile.writeStage(data, temporary)
      }
      try Task.checkCancellation()
      if let fence = self.fence, !fence.isAdmitted(owner: attempt.owner) {
        throw OwnershipError.superseded
      }
      // moveItem fails when the destination already exists, including another journal instance's claim.
      try FileManager.default.moveItem(at: temporary, to: self.path(attempt.owner.id))
      self.active[attempt.id] = attempt.owner.id
    }
    if let fence {
      try fence.withWrite(owner: attempt.owner, perform)
    } else {
      try perform()
    }
  }
  public func update(_ attempt: SensitiveSettingsAttempt) throws {
    let perform: () throws -> Void = {
      guard let current = try self.pending(owner: attempt.owner.id), current.id == attempt.id,
        current.owner == attempt.owner, current.desired == attempt.desired,
        !current.dispatched || attempt.dispatched, attempt.phase != .pending
      else { throw SensitiveSettingsJournalError.changed }
      let data = try JSONEncoder().encode(attempt)
      guard data.count <= Self.maximumBytes else { throw SensitiveSettingsJournalError.unreadable }
      try self.files.write(data, to: self.path(attempt.owner.id))
      if attempt.phase == .unknown { self.active.removeValue(forKey: attempt.id) }
    }
    if let fence {
      try fence.withWrite(owner: attempt.owner, perform)
    } else {
      try perform()
    }
  }
  public func finish(_ attempt: SensitiveSettingsAttempt) throws {
    let perform: () throws -> Void = {
      guard let current = try self.pending(owner: attempt.owner.id), current.id == attempt.id,
        current.owner == attempt.owner, current.desired == attempt.desired
      else { throw SensitiveSettingsJournalError.changed }
      try FileManager.default.removeItem(at: self.path(attempt.owner.id))
      self.active.removeValue(forKey: attempt.id)
    }
    if let fence {
      try fence.withWrite(owner: attempt.owner, perform)
    } else {
      try perform()
    }
  }
  public func releaseUndispatched(_ attempt: SensitiveSettingsAttempt) throws {
    let perform: () throws -> Void = {
      guard attempt.phase == .pending, !attempt.dispatched,
        try self.pending(owner: attempt.owner.id) == attempt
      else { throw SensitiveSettingsJournalError.changed }
      try FileManager.default.removeItem(at: self.path(attempt.owner.id))
      self.active.removeValue(forKey: attempt.id)
    }
    if let fence {
      try fence.withWrite(owner: attempt.owner, perform)
    } else {
      try perform()
    }
  }
  public func removeAccount(_ account: AccountID) throws {
    active = active.filter { $0.value != account }
    let url = path(account)
    do {
      try FileManager.default.removeItem(at: url)
    } catch CocoaError.fileNoSuchFile {
      return
    }
  }
  public func canReconcile(_ attempt: SensitiveSettingsAttempt) async -> Bool {
    active[attempt.id] == nil
  }
}
