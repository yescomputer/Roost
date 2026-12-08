import CryptoKit
public import Foundation
public import RoostDomain
public import RoostIdentity
import Synchronization

/// Synchronous dispatch receipts use a mutex because transport dispatch callbacks cannot await.
/// Prepared intent is durable before dispatch; it remains conservative if its later update fails.
public nonisolated final class ListBannerJournal: Sendable {
  private struct Record: Codable {
    let version: Int
    let account: AccountID
    let receipt: ListBannerReceipt
  }
  private static let maximumBytes = 8192
  private struct State { var files: AccountReceiptStorage }
  private let root: URL
  private let state: Mutex<State>
  public init(root: ApplicationSupportRoot, fence: DurableAccountReceipts? = nil) {
    self.root = root.url
    state = Mutex(
      State(
        files: AccountReceiptStorage(root: root, name: "ListBanners", folders: true, fence: fence)))
  }
  public func synchronize(_ owners: Set<AccountRef>) throws {
    try state.withLock { try $0.files.synchronize(owners) }
  }
  public func removeAccount(_ account: AccountID) throws {
    try state.withLock { try $0.files.removeAccount(account) }
  }
  public func receipt(listID: String, owner: AccountRef) throws -> ListBannerReceipt? {
    try state.withLock { try Self.read(listID, owner: owner, files: $0.files) }
  }
  public func claim(_ receipt: ListBannerReceipt, owner: AccountRef) throws {
    try state.withLock { state in
      guard receipt.valid, try Self.read(receipt.listID, owner: owner, files: state.files) == nil
      else { throw ListBannerError.pending }
      try Self.write(receipt, owner: owner, files: state.files)
    }
  }
  public func update(_ receipt: ListBannerReceipt, owner: AccountRef) throws {
    try state.withLock { state in
      guard receipt.valid,
        let old = try Self.read(receipt.listID, owner: owner, files: state.files),
        old.operation == receipt.operation, old.action == receipt.action,
        !old.uploadDispatched || receipt.uploadDispatched,
        old.mediaID == nil || old.mediaID == receipt.mediaID,
        !old.writePrepared || receipt.writePrepared,
        !old.writeDispatched || receipt.writeDispatched,
        old.writeFence == nil || old.writeFence == receipt.writeFence,
        old.recoveryFence == nil || old.recoveryFence == receipt.recoveryFence
      else { throw ListBannerError.corrupt }
      try Self.write(receipt, owner: owner, files: state.files)
    }
  }
  public func temporaryURL(
    _ temporary: ListBannerReceipt.Temporary, receipt: ListBannerReceipt, owner: AccountRef
  ) throws -> URL {
    try state.withLock { state in
      guard let current = try Self.read(receipt.listID, owner: owner, files: state.files),
        current.operation == receipt.operation, current.temporaryFiles.contains(temporary)
      else { throw ListBannerError.corrupt }
      return try location(temporary, receipt: receipt, owner: owner)
    }
  }
  /// The only removable paths are generated UUID files in this receipt's private directory.
  /// Those names are the verification: a regular file there is unlinked without reading it, so
  /// a truncated upload body cannot block cleanup. One journal write records the result.
  public func cleanupTemporary(_ receipt: ListBannerReceipt, owner: AccountRef) throws
    -> ListBannerReceipt
  {
    try state.withLock { state in
      guard var current = try Self.read(receipt.listID, owner: owner, files: state.files),
        current.operation == receipt.operation
      else { throw ListBannerError.corrupt }
      guard !current.temporaryFiles.isEmpty else { return current }
      for temporary in current.temporaryFiles {
        let url = try location(temporary, receipt: current, owner: owner)
        guard
          let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        else { continue }
        guard info.isRegularFile == true, info.isSymbolicLink != true else {
          throw ListBannerError.corrupt
        }
        try FileManager.default.removeItem(at: url)
      }
      current.temporaryFiles = []
      try Self.write(current, owner: owner, files: state.files)
      return current
    }
  }
  private func location(
    _ temporary: ListBannerReceipt.Temporary, receipt: ListBannerReceipt, owner: AccountRef
  ) throws -> URL {
    root.appendingPathComponent("ListBannerFiles", isDirectory: true)
      .appendingPathComponent(try Data.sortedJSON(owner.id).sha256Hex, isDirectory: true)
      .appendingPathComponent(receipt.operation.uuidString, isDirectory: true)
      .appendingPathComponent(temporary.name.uuidString + ".multipart")
  }
  public func finish(_ receipt: ListBannerReceipt, owner: AccountRef) throws {
    try state.withLock { state in
      guard let current = try Self.read(receipt.listID, owner: owner, files: state.files),
        current.operation == receipt.operation, current.temporaryFiles.isEmpty
      else { throw ListBannerError.corrupt }
      try FileManager.default.removeItem(at: state.files.file(owner, item: receipt.listID))
    }
  }
  private static func read(_ listID: String, owner: AccountRef, files: AccountReceiptStorage) throws
    -> ListBannerReceipt?
  {
    guard !listID.isEmpty, listID.utf8.count <= 1024 else { throw ListBannerError.corrupt }
    guard
      let record: Record = try files.read(
        files.file(owner, item: listID), maximumBytes: maximumBytes,
        corrupt: ListBannerError.corrupt)
    else { return nil }
    guard record.version == 1, record.account == owner.id, record.receipt.listID == listID,
      record.receipt.valid
    else { throw ListBannerError.corrupt }
    return record.receipt
  }
  private static func write(
    _ receipt: ListBannerReceipt, owner: AccountRef, files: AccountReceiptStorage
  ) throws {
    try files.write(
      Record(version: 1, account: owner.id, receipt: receipt),
      to: files.file(owner, item: receipt.listID), owner: owner, maximumBytes: maximumBytes,
      tooLarge: ListBannerError.corrupt)
  }
}
