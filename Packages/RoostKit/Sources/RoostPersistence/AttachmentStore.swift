public import Foundation
public import RoostDomain
public import RoostIdentity
import Synchronization

/// Copies picked files into the account's own attachment directory while access to them lasts.
/// Drafts keep only the returned relative path, never a picker's temporary URL.
///
/// When `gated` is enabled (production and AccountService-managed assemblies), writes require an
/// admitted `AccountRef` session generation and participate in an in-flight drain fence so
/// `AccountService.remove` revokes admission, drains in-flight copies, and deletes the directory
/// before completion or same-ID re-login.
public struct AttachmentStore: AttachmentStoring {
  private struct GateState: Sendable {
    var lastRevision: UInt64 = 0
    var admitted: [AccountID: UInt64] = [:]
    var lastKnownGenerations: [AccountID: UInt64] = [:]
    var retiredGenerations: [AccountID: UInt64] = [:]
    var removing: Set<AccountID> = []
    var inFlightWrites: [AccountID: Int] = [:]
    var drainWaiters: [AccountID: [CheckedContinuation<Void, Never>]] = [:]
  }

  private final class Gate: Sendable {
    let gated: Bool
    let state = Mutex(GateState())

    init(gated: Bool) {
      self.gated = gated
    }

    func synchronize(_ owners: Set<AccountRef>, revision: UInt64) {
      state.withLock { s in
        if revision > 0 {
          guard revision >= s.lastRevision else { return }
          s.lastRevision = revision
        }
        var next: [AccountID: UInt64] = [:]
        for ref in owners {
          let retired = s.retiredGenerations[ref.id] ?? 0
          // A retired or currently-removing generation can never re-open admission; only a
          // strictly newer session generation after removal completes may admit writes again.
          guard ref.sessionGeneration > retired else { continue }
          if let existing = next[ref.id] {
            next[ref.id] = max(existing, ref.sessionGeneration)
          } else {
            next[ref.id] = ref.sessionGeneration
          }
          s.lastKnownGenerations[ref.id] = max(
            s.lastKnownGenerations[ref.id] ?? 0, ref.sessionGeneration)
          s.removing.remove(ref.id)
        }
        s.admitted = next
      }
    }

    func beginRemoval(_ owner: AccountID) {
      state.withLock { s in
        s.removing.insert(owner)
        let current = s.admitted.removeValue(forKey: owner) ?? 0
        let lastKnown = s.lastKnownGenerations[owner] ?? 0
        let ceiling = max(current, lastKnown)
        if ceiling > 0 {
          s.retiredGenerations[owner] = max(s.retiredGenerations[owner] ?? 0, ceiling)
        }
      }
    }

    func enterWrite(owner: AccountRef) throws {
      try state.withLock { s in
        if s.removing.contains(owner.id) {
          throw OwnershipError.superseded
        }
        if gated {
          guard s.admitted[owner.id] == owner.sessionGeneration else {
            throw OwnershipError.superseded
          }
        }
        s.inFlightWrites[owner.id, default: 0] += 1
      }
    }

    func enterUngatedWrite(owner: AccountID) throws {
      try state.withLock { s in
        if s.removing.contains(owner) {
          throw OwnershipError.superseded
        }
        s.inFlightWrites[owner, default: 0] += 1
      }
    }

    func isStillAdmitted(owner: AccountRef) -> Bool {
      state.withLock { s in
        guard !s.removing.contains(owner.id) else { return false }
        if gated {
          return s.admitted[owner.id] == owner.sessionGeneration
        }
        return true
      }
    }

    func isRemoving(_ owner: AccountID) -> Bool {
      state.withLock { $0.removing.contains(owner) }
    }

    func leaveWrite(owner: AccountID) {
      let waiters: [CheckedContinuation<Void, Never>] = state.withLock { s in
        let remaining = max(0, (s.inFlightWrites[owner] ?? 1) - 1)
        if remaining == 0 {
          s.inFlightWrites.removeValue(forKey: owner)
          return s.drainWaiters.removeValue(forKey: owner) ?? []
        }
        s.inFlightWrites[owner] = remaining
        return []
      }
      for waiter in waiters {
        waiter.resume()
      }
    }

    func drainWrites(for owner: AccountID) async {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let shouldResumeImmediately: Bool = state.withLock { s in
          if (s.inFlightWrites[owner] ?? 0) == 0 {
            return true
          }
          s.drainWaiters[owner, default: []].append(continuation)
          return false
        }
        if shouldResumeImmediately {
          continuation.resume()
        }
      }
    }
  }

  private let root: URL
  private let gate: Gate
  private let onBeforeCopy: (@Sendable (AccountID) -> Void)?

  public init(root: URL, gated: Bool = false) {
    self.root = root.appendingPathComponent("roost-attachments-v1")
    self.gate = Gate(gated: gated)
    self.onBeforeCopy = nil
  }

  package init(
    root: URL, gated: Bool, onBeforeCopy: (@Sendable (AccountID) -> Void)? = nil
  ) {
    self.root = root.appendingPathComponent("roost-attachments-v1")
    self.gate = Gate(gated: gated)
    self.onBeforeCopy = onBeforeCopy
  }

  public func synchronize(_ owners: Set<AccountRef>) {
    gate.synchronize(owners, revision: 0)
  }

  public func synchronize(_ owners: Set<AccountRef>, revision: UInt64) {
    gate.synchronize(owners, revision: revision)
  }

  public func beginRemoval(_ owner: AccountID) {
    gate.beginRemoval(owner)
  }

  public func drainAndRemoveAccount(_ owner: AccountID) async throws {
    gate.beginRemoval(owner)
    await gate.drainWrites(for: owner)
    try removeAccount(owner)
  }

  public func importFile(from source: URL, owner: AccountID, contentType: String?) throws
    -> DraftAttachment
  {
    // Production/gated stores forbid untyped AccountID imports that bypass session-generation checks.
    guard !gate.gated else { throw OwnershipError.superseded }
    try gate.enterUngatedWrite(owner: owner)
    defer { gate.leaveWrite(owner: owner) }
    return try performImport(
      from: source, owner: owner, contentType: contentType,
      verifyStillValid: { !gate.isRemoving(owner) })
  }

  public func importFile(from source: URL, owner: AccountRef, contentType: String?) throws
    -> DraftAttachment
  {
    try gate.enterWrite(owner: owner)
    defer { gate.leaveWrite(owner: owner.id) }
    return try performImport(
      from: source, owner: owner.id, contentType: contentType,
      verifyStillValid: { gate.isStillAdmitted(owner: owner) })
  }

  public func importFile(movingFrom source: URL, owner: AccountRef, contentType: String?) throws
    -> DraftAttachment
  {
    // The caller's temporary file is consumed whether or not it joins the account.
    defer { try? FileManager.default.removeItem(at: source) }
    try gate.enterWrite(owner: owner)
    defer { gate.leaveWrite(owner: owner.id) }
    return try performImport(
      from: source, owner: owner.id, contentType: contentType, moving: true,
      verifyStillValid: { gate.isStillAdmitted(owner: owner) })
  }

  private func performImport(
    from source: URL, owner: AccountID, contentType: String?, moving: Bool = false,
    verifyStillValid: () -> Bool
  ) throws -> DraftAttachment {
    let scoped = source.startAccessingSecurityScopedResource()
    defer { if scoped { source.stopAccessingSecurityScopedResource() } }
    onBeforeCopy?(owner)
    guard verifyStillValid() else { throw OwnershipError.superseded }
    let id = UUID()
    let ext = source.pathExtension.lowercased().filter { $0.isLetter || $0.isNumber }
    let name = id.uuidString + (ext.isEmpty ? "" : "." + ext.prefix(8))
    let directory = try accountDirectory(owner)
    let staging = directory.appendingPathComponent(".staging-" + id.uuidString)
    let destination = directory.appendingPathComponent(name)
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      #if os(iOS)
        try FileManager.default.setAttributes(
          [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
          ofItemAtPath: directory.path)
      #endif
    } catch { throw AttachmentError.storageFailed }
    do {
      // An owned temporary file is renamed into place; anything else is copied (a clone on
      // APFS), and the caller's original stays as it was.
      if moving {
        try FileManager.default.moveItem(at: source, to: staging)
      } else {
        try FileManager.default.copyItem(at: source, to: staging)
      }
    } catch {
      try? FileManager.default.removeItem(at: staging)
      throw AttachmentError.sourceUnavailable
    }
    guard verifyStillValid() else {
      try? FileManager.default.removeItem(at: staging)
      throw OwnershipError.superseded
    }
    do { try FileManager.default.moveItem(at: staging, to: destination) } catch {
      try? FileManager.default.removeItem(at: staging)
      throw AttachmentError.storageFailed
    }
    guard verifyStillValid() else {
      try? FileManager.default.removeItem(at: destination)
      throw OwnershipError.superseded
    }
    let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size])
      .flatMap { ($0 as? NSNumber)?.intValue }
    return DraftAttachment(id: id, relativePath: name, contentType: contentType, byteCount: size)
  }

  /// Resolves a draft's attachment inside its owner's directory; any other path is rejected.
  public func url(for attachment: DraftAttachment, owner: AccountID) throws -> URL {
    let url = try referenceURL(for: attachment, owner: owner)
    guard FileManager.default.fileExists(atPath: url.path) else {
      throw AttachmentError.invalidReference
    }
    return url
  }

  private func referenceURL(for attachment: DraftAttachment, owner: AccountID) throws -> URL {
    let name = attachment.relativePath
    guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains("\\"),
      name.hasPrefix(attachment.id.uuidString)
    else { throw AttachmentError.invalidReference }
    return try accountDirectory(owner).appendingPathComponent(name)
  }

  /// Durable cleanup can resume after removal succeeded but its ledger update failed.
  /// Only absence is idempotent; invalid references and every other file error still fail.
  public func removeIfPresent(_ attachment: DraftAttachment, owner: AccountID) throws {
    let url = try referenceURL(for: attachment, owner: owner)
    do { try FileManager.default.removeItem(at: url) } catch CocoaError.fileNoSuchFile { return }
  }

  public func remove(_ attachment: DraftAttachment, owner: AccountID) throws {
    try FileManager.default.removeItem(at: url(for: attachment, owner: owner))
  }

  public func removeAccount(_ owner: AccountID) throws {
    let directory = try accountDirectory(owner)
    do { try FileManager.default.removeItem(at: directory) } catch CocoaError.fileNoSuchFile {
      return
    }
  }

  public func retainAccounts(_ accounts: Set<AccountID>) throws {
    guard FileManager.default.fileExists(atPath: root.path) else { return }
    let allowed = Set(
      try accounts.map { account in
        guard let data = account.storageKey.data(using: .utf8) else {
          throw AttachmentError.storageFailed
        }
        return data.sha256Hex
      })
    let entries = try FileManager.default.contentsOfDirectory(
      at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
    for entry in entries where !allowed.contains(entry.lastPathComponent) {
      do { try FileManager.default.removeItem(at: entry) } catch CocoaError.fileNoSuchFile {
        continue
      }
    }
  }

  private func accountDirectory(_ owner: AccountID) throws -> URL {
    guard let data = owner.storageKey.data(using: .utf8) else {
      throw AttachmentError.storageFailed
    }
    return root.appendingPathComponent(data.sha256Hex, isDirectory: true)
  }
}
