import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostProtocol
import Testing

struct MutedKeywordCapacityTests {
  @Test func claimAtTheExactReadLimitNeverReplacesAReadableFile() throws {
    try verifyByteBoundary("claim")
  }
  @Test func updateAtTheExactReadLimitPreservesTheOriginalPendingReceipt() throws {
    try verifyByteBoundary("update")
  }
  @Test func oversizedFinishPreservesTheOriginalPendingReceipt() throws {
    try verifyByteBoundary("finish")
  }

  private func verifyByteBoundary(_ stage: String) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = AccountRef(id: .init(userID: "SYNTHETIC-byte-owner"), sessionGeneration: 1)
    let journal = MutedKeywordJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try journal.synchronize([owner])
    func receipt() -> MutedKeywordReceipt {
      .init(
        owner: owner.id, operation: .create,
        intent: .init(
          keyword: "SYNTHETIC-tamarisk", surfaces: [.notifications], excludeFollowing: false,
          duration: .forever), oldID: nil, startedAt: Date(timeIntervalSince1970: 1_000))
    }
    let seed = receipt()
    try journal.claim(seed, owner: owner)
    try journal.finish(seed, owner: owner, retiring: ["SYNTHETIC-seed-ID"])
    let file = try #require(
      FileManager.default.contentsOfDirectory(
        at: root.appendingPathComponent("MutedKeywords"), includingPropertiesForKeys: nil
      ).first)
    let idleBytes = try Data(contentsOf: file).count
    let measured = receipt()
    try journal.claim(measured, owner: owner)
    let receiptBytes = try Data(contentsOf: file).count - idleBytes
    try journal.finish(measured, owner: owner)
    let targetIdleBytes = 1_048_576 - (stage == "claim" ? 0 : receiptBytes)
    var budget = targetIdleBytes - idleBytes
    var ids: Set<String> = []
    while budget > 0 {
      var contribution = min(1_027, budget)
      if 0 < budget - contribution && budget - contribution < 12 {
        contribution -= 12 - (budget - contribution)
      }
      let prefix = ids.count.zeroPadded(toWidth: 8)
      ids.insert(prefix + String(repeating: "x", count: contribution - 3 - prefix.count))
      // A compact JSON array adds comma + two quotes + these unescaped ASCII bytes.
      budget -= contribution
    }
    let fill = receipt()
    try journal.claim(fill, owner: owner)
    try journal.finish(fill, owner: owner, retiring: ids)
    #expect(try Data(contentsOf: file).count == targetIdleBytes)
    let pending = receipt()
    if stage != "claim" { try journal.claim(pending, owner: owner) }
    let before = try Data(contentsOf: file)
    #expect(before.count == 1_048_576)
    #expect(throws: (any Error).self) {
      switch stage {
      case "claim": try journal.claim(pending, owner: owner)
      case "update":
        var next = pending
        next.phase = .unknown
        next.dispatched = true
        next.dispatchFence = DispatchFence(try RequestObservationClock().begin(owner))
        try journal.update(next, owner: owner)
      default:
        try journal.finish(
          pending, owner: owner, retiring: [String(repeating: "SYNTHETIC", count: 100)])
      }
    }
    #expect(try Data(contentsOf: file) == before)
    let cold = MutedKeywordJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try cold.synchronize([owner])
    #expect(try cold.pending(owner: owner) == (stage == "claim" ? nil : pending))
    #expect(try cold.retiredIDs(owner: owner) == ids.union(["SYNTHETIC-seed-ID"]))
  }

  @Test func retirementCountLimitKeepsTheLastReadableStateAndItsPendingReceipt() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = AccountRef(id: .init(userID: "SYNTHETIC-capacity-owner"), sessionGeneration: 1)
    let journal = MutedKeywordJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try journal.synchronize([owner])
    let intent = MutedKeywordIntent(
      keyword: "SYNTHETIC-tamarisk", surfaces: [.notifications], excludeFollowing: false,
      duration: .forever)
    let first = MutedKeywordReceipt(owner: owner.id, operation: .create, intent: intent, oldID: nil)
    let ids = Set((0..<4_096).map { "9" + $0.zeroPadded(toWidth: 19) })
    try journal.claim(first, owner: owner)
    try journal.finish(first, owner: owner, retiring: ids)
    #expect(try journal.retiredIDs(owner: owner) == ids)
    let next = MutedKeywordReceipt(owner: owner.id, operation: .create, intent: intent, oldID: nil)
    try journal.claim(next, owner: owner)
    let file = try #require(
      FileManager.default.contentsOfDirectory(
        at: root.appendingPathComponent("MutedKeywords"), includingPropertiesForKeys: nil
      ).first)
    let before = try Data(contentsOf: file)
    #expect(throws: (any Error).self) {
      try journal.finish(next, owner: owner, retiring: ["SYNTHETIC-one-too-many"])
    }
    #expect(try Data(contentsOf: file) == before)
    #expect(try journal.pending(owner: owner) == next)
    #expect(try journal.retiredIDs(owner: owner) == ids)
  }

  @Test func oversizedRetirementNeverPublishesAFileThatItsOwnReaderRejects() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = AccountRef(id: .init(userID: "SYNTHETIC-capacity-owner"), sessionGeneration: 1)
    let journal = MutedKeywordJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try journal.synchronize([owner])
    let receipt = MutedKeywordReceipt(
      owner: owner.id, operation: .create,
      intent: .init(
        keyword: "SYNTHETIC-tamarisk", surfaces: [.notifications], excludeFollowing: false,
        duration: .forever), oldID: nil)
    try journal.claim(receipt, owner: owner)
    let file = try #require(
      FileManager.default.contentsOfDirectory(
        at: root.appendingPathComponent("MutedKeywords"), includingPropertiesForKeys: nil
      ).first)
    let before = try Data(contentsOf: file)
    // Validator's public-API input, extended past 1 MiB without changing the receipt.
    let ids = Set((0..<45_600).map { "9" + $0.zeroPadded(toWidth: 19) })
    #expect(throws: (any Error).self) { try journal.finish(receipt, owner: owner, retiring: ids) }
    #expect(try Data(contentsOf: file) == before)
    #expect(try journal.pending(owner: owner) == receipt)
    #expect(try journal.retiredIDs(owner: owner).isEmpty)
  }
}
