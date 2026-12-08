import Foundation
import RoostDomain
import RoostIdentity

struct MutedKeywordJournalRecord: Codable {
  struct Retirement: Codable {
    let sessionGeneration: UInt64
    var ids: Set<String>
    var revision: UUID
    init(session: UInt64, ids: Set<String>) {
      sessionGeneration = session
      self.ids = ids
      revision = UUID()
    }
  }
  let account: AccountID
  var receipt: MutedKeywordReceipt?
  var retirements: [Retirement]
  enum CodingKeys: String, CodingKey { case version, account, receipt, retirements }
  init(account: AccountID) {
    self.account = account
    receipt = nil
    retirements = []
  }
  init(from decoder: any Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    guard try fields.decode(Int.self, forKey: .version) == 4 else {
      throw NotificationFilterError.persistence
    }
    account = try fields.decode(AccountID.self, forKey: .account)
    guard fields.contains(.receipt) else { throw NotificationFilterError.persistence }
    receipt = try fields.decodeIfPresent(MutedKeywordReceipt.self, forKey: .receipt)
    retirements = try fields.decode([Retirement].self, forKey: .retirements)
  }
  func encode(to encoder: any Encoder) throws {
    var fields = encoder.container(keyedBy: CodingKeys.self)
    try fields.encode(4, forKey: .version)
    try fields.encode(account, forKey: .account)
    try fields.encode(receipt, forKey: .receipt)
    try fields.encode(retirements, forKey: .retirements)
  }
  var retiredIDs: Set<String> { retirements.reduce(into: []) { $0.formUnion($1.ids) } }
  var referencedIDs: Set<String> {
    Set([receipt?.oldID, receipt?.acknowledged?.id].compactMap { $0 })
  }
  var revisions: [UInt64: UUID] {
    Dictionary(uniqueKeysWithValues: retirements.map { ($0.sessionGeneration, $0.revision) })
  }
  mutating func retire(_ ids: Set<String>, session: UInt64, renew: Bool = false) {
    guard !ids.isEmpty else { return }
    if let index = retirements.firstIndex(where: { $0.sessionGeneration == session }) {
      if renew || !ids.isSubset(of: retirements[index].ids) {
        retirements[index].ids.formUnion(ids)
        retirements[index].revision = UUID()
      }
    } else {
      retirements.append(Retirement(session: session, ids: ids))
    }
  }
  mutating func rememberACK(owner: AccountRef) {
    guard let receipt, receipt.operation == .update, let old = receipt.oldID,
      let current = receipt.acknowledged, current.id != old
    else { return }
    retire([old], session: receipt.dispatchFence?.sessionGeneration ?? owner.sessionGeneration)
  }
  mutating func prune(absentFrom present: Set<String>, snapshot: MutedKeywordHistorySnapshot)
    -> Bool
  {
    let keep = present.union(referencedIDs)
    var changed = false
    for index in retirements.indices {
      guard snapshot.revisions[retirements[index].sessionGeneration] == retirements[index].revision
      else { continue }
      let retained = retirements[index].ids.intersection(keep)
      if retained != retirements[index].ids {
        retirements[index].ids = retained
        retirements[index].revision = UUID()
        changed = true
      }
    }
    retirements.removeAll { $0.ids.isEmpty }
    return changed
  }
}
