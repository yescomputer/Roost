public import Foundation
public import RoostDomain
public import RoostIdentity
import Synchronization

public protocol ListBannerFileIO: Sendable {
  func save(_ data: Data, to file: URL) throws
  func remove(_ file: URL) throws
}
public struct SystemListBannerFileIO: ListBannerFileIO {
  public init() {}
  public func save(_ data: Data, to file: URL) throws {
    try AtomicCacheFile().write(data, to: file)
  }
  public func remove(_ file: URL) throws { try FileManager.default.removeItem(at: file) }
}

/// A durable pending directory exists before selection copies or preparation can write files.
/// Only UUID image files in that exclusive directory are removable. Source paths are not stored.
public nonisolated final class ListBannerFileJournal: ListBannerFileStoring {
  public enum Failure: Error { case corrupt, pending }
  private struct Record: Codable {
    let version: Int
    let id: UUID
    let account: AccountID
  }
  private let root: URL
  private let io: any ListBannerFileIO
  private let fence: DurableAccountReceipts?
  private let active = Mutex<[UUID: AccountID]>([:])
  public init(
    root: ApplicationSupportRoot, io: any ListBannerFileIO = SystemListBannerFileIO(),
    fence: DurableAccountReceipts? = nil
  ) {
    self.root = root.url.appendingPathComponent("ListBannerPreparation", isDirectory: true)
    self.io = io
    self.fence = fence
  }
  public func begin(owner: AccountRef) throws -> UUID {
    try beginImpl(account: owner.id) { operation in
      if let fence {
        return try fence.withWrite(owner: owner, operation)
      }
      return try operation()
    }
  }
  private func beginImpl(
    account owner: AccountID,
    guarded: (() throws -> UUID) throws -> UUID
  ) throws -> UUID {
    try guarded {
      try self.active.withLock { active in
        let id = UUID()
        try self.protectDirectory(self.root)
        let receiptsRoot = self.root.appendingPathComponent("receipts", isDirectory: true)
        try self.protectDirectory(receiptsRoot)
        let partition = try self.partitionDirectory(for: owner)
        try self.protectDirectory(partition)
        try self.io.save(
          JSONEncoder().encode(Record(version: 1, id: id, account: owner)),
          to: self.partitionedReceipt(id, owner: owner))
        // A failure here leaves the already durable pending record for the next launch.
        try self.protectDirectory(self.root.appendingPathComponent("files", isDirectory: true))
        try self.protectDirectory(self.directory(id))
        active[id] = owner
        return id
      }
    }
  }
  public func withDirectory<Value>(
    _ id: UUID, owner: AccountRef, operation: (URL) throws -> Value
  ) throws -> Value {
    func perform() throws -> Value {
      try active.withLock { active in
        guard active[id] == owner.id, try read(id, ownerHint: owner.id).account == owner.id else {
          throw Failure.corrupt
        }
        try checkDirectory(directory(id))
        return try operation(directory(id))
      }
    }
    if let fence {
      return try fence.withWrite(owner: owner) { try perform() }
    }
    return try perform()
  }
  public func discard(_ id: UUID, owner: AccountRef) throws {
    try discardImpl(id, owner: owner.id)
  }
  private func discardImpl(_ id: UUID, owner: AccountID) throws {
    try active.withLock { active in
      defer { active.removeValue(forKey: id) }
      guard let receiptFile = try locateReceipt(id, ownerHint: owner) else {
        guard !FileManager.default.fileExists(atPath: directory(id).path) else {
          throw Failure.corrupt
        }
        return
      }
      guard try readReceiptFile(receiptFile, expectedID: id).account == owner else {
        throw Failure.corrupt
      }
      try clean(id, receiptFile: receiptFile)
    }
  }
  /// Authoritatively revokes active preparation handles and deletes all receipts and copied banner
  /// files belonging to `owner` during account removal. Account-partitioned receipts isolate
  /// `owner` from corruption in other accounts while propagating I/O failures for `owner`.
  public func removeAccount(_ owner: AccountID) throws {
    try active.withLock { active in
      for (id, account) in active where account == owner {
        active.removeValue(forKey: id)
      }
      guard FileManager.default.fileExists(atPath: root.path) else { return }
      try checkDirectory(root)
      let receiptsRoot = root.appendingPathComponent("receipts", isDirectory: true)
      guard FileManager.default.fileExists(atPath: receiptsRoot.path) else { return }
      try checkDirectory(receiptsRoot)
      // 1. Account-partitioned receipts owned exclusively by `owner`.
      let partition = try partitionDirectory(for: owner)
      if FileManager.default.fileExists(atPath: partition.path) {
        try checkDirectory(partition)
        let entries = try FileManager.default.contentsOfDirectory(
          at: partition, includingPropertiesForKeys: nil)
        for file in entries {
          let stem = file.deletingPathExtension().lastPathComponent
          if let id = UUID(uuidString: stem) {
            let record = try readReceiptFile(file, expectedID: id)
            guard record.account == owner else { throw Failure.corrupt }
            try clean(id, receiptFile: file)
          } else {
            try io.remove(file)
          }
        }
        do {
          try FileManager.default.removeItem(at: partition)
        } catch CocoaError.fileNoSuchFile {}
      }
      // 2. Legacy flat receipts (`receipts/<uuid>.json`): remove entries belonging to `owner`,
      // skip valid entries proven to belong to another account, and fail on unidentifiable corrupt
      // flat receipts rather than silently marking removal complete while target files remain.
      let rootEntries = try FileManager.default.contentsOfDirectory(
        at: receiptsRoot,
        includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
      for file in rootEntries {
        let values = try file.resourceValues(
          forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
        if values.isDirectory == true && values.isSymbolicLink != true { continue }
        guard values.isSymbolicLink != true, values.isRegularFile == true,
          file.pathExtension == "json",
          let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent)
        else { throw Failure.corrupt }
        let record = try readReceiptFile(file, expectedID: id)
        guard record.account == owner else { continue }
        try clean(id, receiptFile: file)
      }
    }
  }
  /// Called at launch. In-process work is excluded; failed entries stay on disk for another try.
  @discardableResult public func retryPending() throws -> Int {
    try active.withLock { active in
      var failures = 0
      for entry in try pendingEntries() where active[entry.id] == nil {
        try Task.checkCancellation()
        do {
          _ = try readReceiptFile(entry.file, expectedID: entry.id)
          try clean(entry.id, receiptFile: entry.file)
        } catch is CancellationError {
          throw CancellationError()
        } catch { failures += 1 }
      }
      return failures
    }
  }
  public func pendingIDs() throws -> [UUID] {
    try active.withLock { _ in try pendingEntries().map(\.id) }
  }
  private func partitionDirectory(for owner: AccountID) throws -> URL {
    let digest = try Data.sortedJSON(owner).sha256Hex
    return root.appendingPathComponent("receipts", isDirectory: true)
      .appendingPathComponent(digest, isDirectory: true)
  }
  private func partitionedReceipt(_ id: UUID, owner: AccountID) throws -> URL {
    try partitionDirectory(for: owner).appendingPathComponent(id.uuidString + ".json")
  }
  private func legacyReceipt(_ id: UUID) -> URL {
    root.appendingPathComponent("receipts", isDirectory: true)
      .appendingPathComponent(id.uuidString + ".json")
  }
  private func locateReceipt(_ id: UUID, ownerHint: AccountID?) throws -> URL? {
    if let ownerHint {
      let partitioned = try partitionedReceipt(id, owner: ownerHint)
      if FileManager.default.fileExists(atPath: partitioned.path) { return partitioned }
    }
    let flat = legacyReceipt(id)
    if FileManager.default.fileExists(atPath: flat.path) { return flat }
    return try pendingEntries().first(where: { $0.id == id })?.file
  }
  private func directory(_ id: UUID) -> URL {
    root.appendingPathComponent("files", isDirectory: true).appendingPathComponent(
      id.uuidString, isDirectory: true)
  }
  private func pendingEntries() throws -> [(id: UUID, file: URL)] {
    guard FileManager.default.fileExists(atPath: root.path) else { return [] }
    try checkDirectory(root)
    let receipts = root.appendingPathComponent("receipts", isDirectory: true)
    guard FileManager.default.fileExists(atPath: receipts.path) else { return [] }
    try checkDirectory(receipts)
    var results: [(id: UUID, file: URL)] = []
    for item in try FileManager.default.contentsOfDirectory(
      at: receipts, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    {
      let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
      guard values.isSymbolicLink != true else { throw Failure.corrupt }
      if values.isDirectory == true {
        try checkDirectory(item)
        for child in try FileManager.default.contentsOfDirectory(
          at: item, includingPropertiesForKeys: nil)
        {
          guard child.pathExtension == "json",
            let id = UUID(uuidString: child.deletingPathExtension().lastPathComponent)
          else { throw Failure.corrupt }
          results.append((id: id, file: child))
        }
      } else {
        guard item.pathExtension == "json",
          let id = UUID(uuidString: item.deletingPathExtension().lastPathComponent)
        else { throw Failure.corrupt }
        results.append((id: id, file: item))
      }
    }
    return results
  }
  private func read(_ id: UUID, ownerHint: AccountID? = nil) throws -> Record {
    try checkDirectory(root)
    try checkDirectory(root.appendingPathComponent("receipts", isDirectory: true))
    guard let file = try locateReceipt(id, ownerHint: ownerHint) else { throw Failure.corrupt }
    return try readReceiptFile(file, expectedID: id)
  }
  private func readReceiptFile(_ file: URL, expectedID: UUID) throws -> Record {
    let info = try file.resourceValues(forKeys: [
      .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
    ])
    guard info.isRegularFile == true, info.isSymbolicLink != true,
      let bytes = info.fileSize, bytes <= 4096
    else { throw Failure.corrupt }
    let record: Record
    do {
      record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: file))
    } catch {
      throw Failure.corrupt
    }
    guard record.version == 1, record.id == expectedID, !record.account.userID.isEmpty else {
      throw Failure.corrupt
    }
    return record
  }
  private func clean(_ id: UUID, receiptFile: URL) throws {
    let files = directory(id)
    if FileManager.default.fileExists(atPath: files.path) {
      try checkDirectory(root.appendingPathComponent("files", isDirectory: true))
      try checkDirectory(files)
      let inventory = try FileManager.default.contentsOfDirectory(
        at: files, includingPropertiesForKeys: nil)
      // Validate the complete inventory before removing anything. No symlink is followed.
      for file in inventory {
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true,
          ["png", "jpg", "jpeg", "heic", "heif"].contains(file.pathExtension.lowercased()),
          UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil
        else { throw Failure.corrupt }
      }
      for file in inventory { try io.remove(file) }
      try io.remove(files)
    }
    // The pending record is removed last, including after a previous partial cleanup.
    try io.remove(receiptFile)
  }
  private func checkDirectory(_ file: URL) throws {
    let info = try file.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard info.isDirectory == true, info.isSymbolicLink != true else { throw Failure.corrupt }
  }
  private func protectDirectory(_ file: URL) throws {
    var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
    #if os(iOS)
      attributes[.protectionKey] = FileProtectionType.complete
    #endif
    try FileManager.default.createDirectory(
      at: file, withIntermediateDirectories: true, attributes: attributes)
    try checkDirectory(file)
  }
}
