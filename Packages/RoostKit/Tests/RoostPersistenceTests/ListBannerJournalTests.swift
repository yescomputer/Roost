import CryptoKit
import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import Testing

struct ListBannerJournalTests {
  let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-banner-owner"), sessionGeneration: 1)
  func directory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  }
  func journal(_ root: URL, owner: AccountRef) throws -> ListBannerJournal {
    let journal = ListBannerJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try journal.synchronize([owner])
    return journal
  }
  func recordFile(_ root: URL) throws -> URL {
    let files = try #require(
      FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects
        as? [URL])
    return try #require(files.first { $0.pathExtension == "json" })
  }
  @Test(arguments: [ListBannerAction.set, .remove])
  func eachDurablePhaseSurvivesReopenAndRejectsRegressingOrForeignUpdates(
    _ action: ListBannerAction
  ) throws {
    let root = directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let first = try journal(root, owner: owner)
    var receipt = ListBannerReceipt(listID: "SYNTHETIC-list", action: action)
    try first.claim(receipt, owner: owner)
    if action == .set {
      receipt.uploadDispatched = true
      try first.update(receipt, owner: owner)
      #expect(
        try journal(root, owner: owner).receipt(listID: receipt.listID, owner: owner) == receipt)
      receipt.mediaID = "SYNTHETIC-opaque-media"
      try first.update(receipt, owner: owner)
    }
    receipt.writePrepared = true
    try first.update(receipt, owner: owner)
    #expect(
      try journal(root, owner: owner).receipt(listID: receipt.listID, owner: owner) == receipt)
    receipt.writeDispatched = true
    try first.update(receipt, owner: owner)
    let reopened = try journal(root, owner: owner)
    #expect(try reopened.receipt(listID: receipt.listID, owner: owner) == receipt)
    var regressed = receipt
    regressed.writeDispatched = false
    #expect(throws: (any Error).self) { try reopened.update(regressed, owner: owner) }
    #expect(throws: (any Error).self) {
      try reopened.claim(ListBannerReceipt(listID: receipt.listID, action: action), owner: owner)
    }
    let replacement = AccountRef(id: owner.id, sessionGeneration: 2)
    try reopened.synchronize([replacement])
    #expect(throws: (any Error).self) { try reopened.receipt(listID: receipt.listID, owner: owner) }
    #expect(try reopened.receipt(listID: receipt.listID, owner: replacement) == receipt)
    try reopened.finish(receipt, owner: replacement)
    #expect(try reopened.receipt(listID: receipt.listID, owner: replacement) == nil)
  }
  @Test func missingOrNullTemporaryFilesAndFutureEnvelopeAreRejected() throws {
    let root = directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let first = try journal(root, owner: owner)
    let receipt = ListBannerReceipt(listID: "SYNTHETIC-list", action: .remove)
    try first.claim(receipt, owner: owner)
    let file = try recordFile(root)
    var object = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    var body = try #require(object["receipt"] as? [String: Any])
    #expect(
      try journal(root, owner: owner).receipt(listID: receipt.listID, owner: owner) == receipt)
    body.removeValue(forKey: "temporaryFiles")
    object["receipt"] = body
    try JSONSerialization.data(withJSONObject: object).write(to: file)
    #expect(throws: (any Error).self) {
      try journal(root, owner: owner).receipt(listID: receipt.listID, owner: owner)
    }
    body["temporaryFiles"] = NSNull()
    object["receipt"] = body
    try JSONSerialization.data(withJSONObject: object).write(to: file)
    #expect(throws: (any Error).self) {
      try journal(root, owner: owner).receipt(listID: receipt.listID, owner: owner)
    }
    body["temporaryFiles"] = []
    object["receipt"] = body
    object["version"] = 2
    try JSONSerialization.data(withJSONObject: object).write(to: file)
    #expect(throws: (any Error).self) {
      try journal(root, owner: owner).receipt(listID: receipt.listID, owner: owner)
    }
  }
  @Test func dispatchFencesSurviveColdReloadAndRejectRegressionOrNull() throws {
    let root = directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let journal = try journal(root, owner: owner)
    let listID = "SYNTHETIC-dispatched-list"
    var dispatched = ListBannerReceipt(listID: listID, action: .set)
    try journal.claim(dispatched, owner: owner)
    dispatched.uploadDispatched = true
    dispatched.mediaID = "SYNTHETIC-media"
    dispatched.writePrepared = true
    dispatched.writeDispatched = true
    try journal.update(dispatched, owner: owner)
    let file = try recordFile(root)
    var old = try #require(try journal.receipt(listID: listID, owner: owner))
    #expect(old.writeDispatched && old.writeFence == nil && old.recoveryFence == nil)
    let clock = UUID()
    old.writeFence = .init(clock: clock, sessionGeneration: owner.sessionGeneration, sequence: 10)
    old.recoveryFence = .init(
      clock: clock, sessionGeneration: owner.sessionGeneration, sequence: 12)
    try journal.update(old, owner: owner)
    let reopened = try self.journal(root, owner: owner)
    #expect(try reopened.receipt(listID: listID, owner: owner) == old)
    var regressed = old
    regressed.writeFence = .init(
      clock: clock, sessionGeneration: owner.sessionGeneration, sequence: 9)
    #expect(throws: (any Error).self) { try reopened.update(regressed, owner: owner) }
    var object = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    var body = try #require(object["receipt"] as? [String: Any])
    body["recoveryFence"] = NSNull()
    object["receipt"] = body
    try JSONSerialization.data(withJSONObject: object).write(to: file)
    #expect(throws: (any Error).self) { try reopened.receipt(listID: listID, owner: owner) }
  }
  /// A registered private file is unlinked by name without reading it, so a truncated or
  /// rewritten upload body cannot block cleanup; a link is never followed or removed.
  @Test(arguments: ["matching", "missing", "wrong-hash", "symlink"], [false, true])
  func cleanupUnlinksRegisteredFilesWithoutReadingThemAndRetainsLinks(
    _ mode: String, _ cold: Bool
  ) throws {
    let root = directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let first = try journal(root, owner: owner)
    let source = root.appendingPathComponent("SYNTHETIC-shared-source.png")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let bytes = Data("SYNTHETIC multipart body".utf8)
    try bytes.write(to: source)
    var receipt = ListBannerReceipt(listID: "SYNTHETIC-list", action: .set)
    receipt.uploadDispatched = true
    let temporary = ListBannerReceipt.Temporary(
      name: UUID(), sha256: SHA256.hash(data: bytes).lowercaseHex)
    receipt.temporaryFiles = [temporary]
    try first.claim(receipt, owner: owner)
    let file = try first.temporaryURL(temporary, receipt: receipt, owner: owner)
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    switch mode {
    case "matching": try bytes.write(to: file)
    case "wrong-hash": try Data("SYNTHETIC replaced body".utf8).write(to: file)
    case "symlink": try FileManager.default.createSymbolicLink(at: file, withDestinationURL: source)
    default: break
    }
    let current = cold ? try journal(root, owner: owner) : first
    #expect(throws: (any Error).self) { try current.finish(receipt, owner: owner) }
    if mode == "symlink" {
      #expect(throws: (any Error).self) { try current.cleanupTemporary(receipt, owner: owner) }
      #expect(try current.receipt(listID: receipt.listID, owner: owner) == receipt)
      #expect(FileManager.default.fileExists(atPath: file.path))
    } else {
      let cleaned = try current.cleanupTemporary(receipt, owner: owner)
      #expect(cleaned.temporaryFiles.isEmpty)
      #expect(!FileManager.default.fileExists(atPath: file.path))
      try current.finish(cleaned, owner: owner)
      #expect(try current.receipt(listID: receipt.listID, owner: owner) == nil)
    }
    #expect(try Data(contentsOf: source) == bytes)
  }
}
