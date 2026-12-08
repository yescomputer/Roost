import Foundation
public import RoostDomain
public import RoostIdentity

/// Records only stable identity and confirmation, so a cold restart checks an accepted
/// delete before offering another write. No list names, member identities or credentials.
public actor ListDeletionJournal {
  private struct Record: Codable {
    let version: Int
    let account: AccountID
    let receipt: ListDeletionReceipt
  }
  private static let maximumBytes = 4096
  private var files: AccountReceiptStorage
  public init(root: ApplicationSupportRoot, fence: DurableAccountReceipts? = nil) {
    files = AccountReceiptStorage(root: root, name: "ListDeletion", folders: true, fence: fence)
  }

  public func synchronize(_ owners: Set<AccountRef>) throws { try files.synchronize(owners) }
  public func removeAccount(_ account: AccountID) throws { try files.removeAccount(account) }

  public func deletion(list: String, owner: AccountRef) throws -> ListDeletionReceipt? {
    guard
      let record: Record = try files.read(
        location(list: list, owner: owner), maximumBytes: 4096,
        corrupt: ListManagementError.corruptJournal)
    else { return nil }
    guard record.version == 1, record.account == owner.id, record.receipt.list == list,
      !record.receipt.confirmed || record.receipt.acknowledged
    else { throw ListManagementError.corruptJournal }
    return record.receipt
  }
  /// Called only after a new owner read. A prior accepted delete is never replaced.
  public func claimDeletion(list: String, owner: AccountRef) throws -> ListDeletionReceipt {
    if let old = try deletion(list: list, owner: owner), old.acknowledged {
      throw ListManagementError.unconfirmed
    }
    let value = ListDeletionReceipt(operation: UUID(), list: list)
    try write(value, owner: owner)
    return value
  }
  public func acknowledgeDeletion(_ receipt: ListDeletionReceipt, owner: AccountRef) throws {
    guard var value = try deletion(list: receipt.list, owner: owner),
      value.operation == receipt.operation
    else {
      throw ListManagementError.corruptJournal
    }
    value.acknowledged = true
    try write(value, owner: owner)
  }
  public func confirmDeletion(_ receipt: ListDeletionReceipt, owner: AccountRef) throws {
    guard var value = try deletion(list: receipt.list, owner: owner),
      value.operation == receipt.operation,
      value.acknowledged
    else { throw ListManagementError.corruptJournal }
    value.confirmed = true
    try write(value, owner: owner)
  }
  private func write(_ receipt: ListDeletionReceipt, owner: AccountRef) throws {
    try files.write(
      Record(version: 1, account: owner.id, receipt: receipt),
      to: location(list: receipt.list, owner: owner), owner: owner,
      maximumBytes: Self.maximumBytes,
      tooLarge: ListManagementError.corruptJournal)
  }
  private func location(list: String, owner: AccountRef) throws -> URL {
    let url = try files.file(owner, item: list)
    guard !list.isEmpty, list.utf8.count <= 1024 else { throw ListManagementError.rejected }
    return url
  }
}
