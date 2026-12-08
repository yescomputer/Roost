public import Foundation
public import RoostDomain
public import RoostIdentity

/// A bounded, protected receipt outside the disposable timeline cache. Account removal
/// deletes it; session replacement keeps durable identity but invalidates in-flight access.
public actor ListCreationJournal {
  private struct Record: Codable {
    let version: Int
    let account: AccountID
    let receipt: ListCreationReceipt
  }
  private static let maximumBytes = 16_384
  private var files: AccountReceiptStorage
  public init(root: ApplicationSupportRoot, fence: DurableAccountReceipts? = nil) {
    files = AccountReceiptStorage(root: root, name: "ListCreation", folders: false, fence: fence)
  }

  public func synchronize(_ owners: Set<AccountRef>) throws { try files.synchronize(owners) }
  public func removeAccount(_ account: AccountID) throws { try files.removeAccount(account) }

  public func receipt(owner: AccountRef) throws -> ListCreationReceipt? {
    guard
      let record: Record = try files.read(
        files.file(owner), maximumBytes: 16_384, corrupt: ListManagementError.corruptJournal)
    else { return nil }
    guard record.version == 1, record.account == owner.id,
      record.receipt.details.name.utf8.count <= 1024,
      record.receipt.details.description.utf8.count <= 4096,
      record.receipt.listID.map({ !$0.isEmpty && $0.utf8.count <= 1024 }) ?? true,
      !record.receipt.confirmed || record.receipt.listID != nil
    else { throw ListManagementError.corruptJournal }
    return record.receipt
  }

  public func claim(_ details: ListDetails, owner: AccountRef) throws -> ListCreationReceipt {
    if let prior = try receipt(owner: owner), !prior.confirmed {
      throw ListManagementError.uncertainCreation
    }
    guard details.name.utf8.count <= 1024, details.description.utf8.count <= 4096 else {
      throw ListManagementError.invalidFields
    }
    let receipt = ListCreationReceipt(operation: UUID(), details: details)
    try write(receipt, owner: owner)
    return receipt
  }

  public func identify(_ listID: String, operation: UUID, owner: AccountRef) throws {
    guard !listID.isEmpty, listID.utf8.count <= 1024,
      var receipt = try receipt(owner: owner), receipt.operation == operation,
      receipt.listID == nil || receipt.listID == listID, !receipt.confirmed
    else { throw ListManagementError.corruptJournal }
    receipt.listID = listID
    try write(receipt, owner: owner)
  }

  public func confirm(operation: UUID, owner: AccountRef) throws {
    guard var receipt = try receipt(owner: owner), receipt.operation == operation,
      receipt.listID != nil
    else { throw ListManagementError.corruptJournal }
    receipt.confirmed = true
    try write(receipt, owner: owner)
  }

  /// Only used for a pipeline refusal that proves no HTTP write was sent.
  public func releaseUnsent(operation: UUID, owner: AccountRef) throws {
    guard let receipt = try receipt(owner: owner), receipt.operation == operation,
      receipt.listID == nil, !receipt.confirmed
    else { throw ListManagementError.corruptJournal }
    try FileManager.default.removeItem(at: files.file(owner))
  }

  private func write(_ receipt: ListCreationReceipt, owner: AccountRef) throws {
    try files.write(
      Record(version: 1, account: owner.id, receipt: receipt), to: files.file(owner),
      owner: owner, maximumBytes: Self.maximumBytes, tooLarge: ListManagementError.corruptJournal)
  }
}
