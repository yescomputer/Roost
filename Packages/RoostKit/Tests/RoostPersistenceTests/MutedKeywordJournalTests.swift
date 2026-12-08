import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostProtocol
import Testing

struct MutedKeywordJournalTests {

  @Test func retiredHistorySurvivesLaterReceiptsAndIsIsolatedFromOtherAccountsAndStaleSessions()
    throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let first = AccountRef(id: .init(userID: "SYNTHETIC-owner"), sessionGeneration: 1)
    let other = AccountRef(id: .init(userID: "SYNTHETIC-other-owner"), sessionGeneration: 1)
    let journal = MutedKeywordJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try journal.synchronize([first, other])
    let intent = MutedKeywordIntent(
      keyword: "SYNTHETIC-word", surfaces: [.notifications], excludeFollowing: false,
      duration: .forever)
    let receipt = MutedKeywordReceipt(
      owner: first.id, operation: .update, intent: intent, oldID: "SYNTHETIC-retired-A")
    try journal.claim(receipt, owner: first)
    try journal.finish(receipt, owner: first, retiring: ["SYNTHETIC-retired-A"])
    let cold = MutedKeywordJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    let next = AccountRef(id: first.id, sessionGeneration: 2)
    try cold.synchronize([next, other])
    #expect(try cold.retiredIDs(owner: next) == ["SYNTHETIC-retired-A"])
    #expect(try cold.retiredIDs(owner: other).isEmpty)
    #expect(throws: OwnershipError.self) { try cold.retiredIDs(owner: first) }
    #expect(throws: NotificationFilterError.staleIdentity) {
      try cold.claim(receipt, owner: next)
    }
    let later = MutedKeywordReceipt(
      owner: next.id, operation: .create, intent: intent, oldID: nil)
    try cold.claim(later, owner: next)
    try cold.finish(later, owner: next)
    #expect(try cold.retiredIDs(owner: next) == ["SYNTHETIC-retired-A"])
    #expect(try cold.retiredIDs(owner: other).isEmpty)
    let otherReceipt = MutedKeywordReceipt(
      owner: other.id, operation: .update, intent: intent, oldID: "SYNTHETIC-retired-A")
    try cold.claim(otherReceipt, owner: other)
    #expect(try cold.pending(owner: other) == otherReceipt)
  }

  @Test func coldReadPreservesIntentBothOpaqueIdentitiesAndUnknownFences() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = AccountRef(id: .init(userID: "SYNTHETIC-owner"), sessionGeneration: 1)
    let intent = MutedKeywordIntent(
      keyword: "SYNTHETIC-word", surfaces: [.notifications], excludeFollowing: false,
      duration: .week)
    let journal = MutedKeywordJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try journal.synchronize([owner])
    var receipt = MutedKeywordReceipt(
      owner: owner.id, operation: .update, intent: intent, oldID: "SYNTHETIC-old")
    try journal.claim(receipt, owner: owner)
    receipt.phase = .unknown
    receipt.dispatched = true
    let clock = RequestObservationClock()
    receipt.dispatchFence = DispatchFence(try clock.begin(owner))
    receipt.recoveryFence = DispatchFence(try clock.begin(owner))
    try journal.update(receipt, owner: owner)
    let reopened = MutedKeywordJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    let newOwner = AccountRef(id: owner.id, sessionGeneration: 2)
    try reopened.synchronize([newOwner])
    #expect(try reopened.pending(owner: newOwner) == receipt)
    #expect(throws: OwnershipError.self) { try reopened.pending(owner: owner) }
    let file = try #require(
      FileManager.default.contentsOfDirectory(
        at: root.appendingPathComponent("MutedKeywords"), includingPropertiesForKeys: nil
      ).first)
    #expect(
      try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        == 0o600)
  }
  @Test(arguments: [0, 5, 999]) func unsupportedVersionsStayUnmodifiedAndNeverBecomeEmpty(
    _ version: Int
  ) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = AccountRef(id: .init(userID: "SYNTHETIC-owner"), sessionGeneration: 1)
    let journal = MutedKeywordJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try journal.synchronize([owner])
    let receipt = MutedKeywordReceipt(
      owner: owner.id, operation: .create,
      intent: .init(
        keyword: "SYNTHETIC-word", surfaces: [.notifications], excludeFollowing: true,
        duration: .forever), oldID: nil)
    try journal.claim(receipt, owner: owner)
    let file = try #require(
      FileManager.default.contentsOfDirectory(
        at: root.appendingPathComponent("MutedKeywords"), includingPropertiesForKeys: nil
      ).first)
    var object = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    object["version"] = version
    let bytes = try JSONSerialization.data(withJSONObject: object)
    try bytes.write(to: file)
    let cold = MutedKeywordJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try cold.synchronize([owner])
    #expect(throws: (any Error).self) { try cold.pending(owner: owner) }
    #expect(try Data(contentsOf: file) == bytes)
  }
}
