import Foundation
public import RoostDomain
public import RoostIdentity

/// Small durable receipts beside the database, outside cache cleanup. No text or credentials.
public actor PollVoteJournal: PollVoteJournaling {
  private struct Record: Codable {
    let version: Int
    let account: AccountID
    let post: PostIdentity
    let cardURI: String
    let receipt: PollVoteReceipt
  }
  private struct Identity: Encodable {
    let post: PostIdentity
    let cardURI: String
  }
  private static let maximumBytes = 16_384
  private var files: AccountReceiptStorage
  public init(root: ApplicationSupportRoot, fence: DurableAccountReceipts? = nil) {
    files = AccountReceiptStorage(root: root, name: "PollVotes", folders: true, fence: fence)
  }

  public func synchronize(_ owners: Set<AccountRef>) throws { try files.synchronize(owners) }
  public func removeAccount(_ account: AccountID) throws { try files.removeAccount(account) }

  public func receipt(for target: PollVoteTarget) throws -> PollVoteReceipt? {
    guard
      let record: Record = try files.read(
        location(target), maximumBytes: 16_384, corrupt: PollVoteError.corruptJournal)
    else { return nil }
    guard record.version == 1, record.account == target.owner.id, record.post == target.post,
      record.cardURI == target.cardURI,
      ["choice1", "choice2", "choice3", "choice4"].contains(record.receipt.choice.rawValue)
    else { throw PollVoteError.corruptJournal }
    return record.receipt
  }

  public func claim(_ choice: PollChoiceID, for target: PollVoteTarget) throws {
    if let existing = try receipt(for: target) {
      throw existing.confirmed ? PollVoteError.alreadyVoted : PollVoteError.uncertain
    }
    try write(PollVoteReceipt(choice: choice, confirmed: false), target: target)
  }

  public func confirm(_ choice: PollChoiceID, for target: PollVoteTarget) throws {
    guard let existing = try receipt(for: target), existing.choice == choice else {
      throw PollVoteError.corruptJournal
    }
    try write(PollVoteReceipt(choice: choice, confirmed: true), target: target)
  }

  public func reconcileConfirmed(_ choice: PollChoiceID, for target: PollVoteTarget) throws {
    guard try receipt(for: target) != nil,
      ["choice1", "choice2", "choice3", "choice4"].contains(choice.rawValue)
    else {
      throw PollVoteError.corruptJournal
    }
    try write(PollVoteReceipt(choice: choice, confirmed: true), target: target)
  }

  public func releaseUnsent(_ choice: PollChoiceID, for target: PollVoteTarget) throws {
    guard let existing = try receipt(for: target), existing.choice == choice,
      !existing.confirmed
    else { return }
    try FileManager.default.removeItem(at: location(target))
  }

  private func write(_ receipt: PollVoteReceipt, target: PollVoteTarget) throws {
    try files.write(
      Record(
        version: 1, account: target.owner.id, post: target.post, cardURI: target.cardURI,
        receipt: receipt), to: location(target), owner: target.owner,
      maximumBytes: Self.maximumBytes,
      tooLarge: PollVoteError.corruptJournal)
  }

  private func location(_ target: PollVoteTarget) throws -> URL {
    try files.file(target.owner, item: Identity(post: target.post, cardURI: target.cardURI))
  }
}
