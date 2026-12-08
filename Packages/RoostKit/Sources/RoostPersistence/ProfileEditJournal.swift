public import Foundation
public import RoostDomain
public import RoostIdentity

/// One protected intent per account. Image bytes, birthday metadata and credentials are never written.
public actor ProfileEditJournal {
  private struct Record: Codable {
    let version: Int
    let account: AccountID
    let receipt: ProfileEditReceipt
  }
  private static let maximumBytes = 16_384
  private var files: AccountReceiptStorage
  public init(root: ApplicationSupportRoot, fence: DurableAccountReceipts? = nil) {
    files = AccountReceiptStorage(root: root, name: "ProfileEditing", folders: false, fence: fence)
  }
  public func synchronize(_ owners: Set<AccountRef>) throws { try files.synchronize(owners) }
  public func removeAccount(_ account: AccountID) throws { try files.removeAccount(account) }
  public func receipt(owner: AccountRef) throws -> ProfileEditReceipt? {
    guard
      let record: Record = try files.read(
        files.file(owner), maximumBytes: Self.maximumBytes,
        corrupt: ProfileEditingError.corruptJournal)
    else { return nil }
    guard record.version == 1, record.account == owner.id,
      ProfileEditValidation.valid(record.receipt.fields)
    else { throw ProfileEditingError.corruptJournal }
    return record.receipt
  }
  public func claim(_ fields: OwnProfileFields, operation: UUID, owner: AccountRef) throws
    -> ProfileEditReceipt
  {
    try claimImage(fields, action: .text, operation: operation, owner: owner)
  }
  public func claimImage(
    _ fields: OwnProfileFields, action: ProfileEditAction, operation: UUID,
    owner: AccountRef
  ) throws -> ProfileEditReceipt {
    guard ProfileEditValidation.valid(fields) else { throw ProfileEditingError.invalidFields }
    guard try receipt(owner: owner) == nil else { throw ProfileEditingError.uncertain }
    let receipt = ProfileEditReceipt(operation: operation, fields: fields, action: action)
    try files.write(
      Record(version: 1, account: owner.id, receipt: receipt), to: files.file(owner),
      owner: owner, maximumBytes: Self.maximumBytes,
      tooLarge: ProfileEditingError.corruptJournal)
    return receipt
  }
  public func finish(operation: UUID, owner: AccountRef) throws {
    guard try receipt(owner: owner)?.operation == operation else {
      throw ProfileEditingError.corruptJournal
    }
    try FileManager.default.removeItem(at: files.file(owner))
  }
}
