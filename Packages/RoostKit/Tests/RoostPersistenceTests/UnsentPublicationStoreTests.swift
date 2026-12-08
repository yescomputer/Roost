import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import SwiftData
import Testing

@testable import RoostPersistence

@MainActor struct UnsentPublicationStoreTests {
  private func owner(_ persistence: PersistenceActor) async throws -> AccountRef {
    let owner = AccountRef(
      id: AccountID(userID: "SYNTHETIC-old-encoder-owner"), sessionGeneration: 1)
    let context = UUID()
    try await persistence.beginLogin(account: owner.id, contextID: context)
    try await persistence.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: owner.id, loginContextID: context),
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await persistence.commitLogin(contextID: context)
    try await persistence.finishLoginCleanup(contextID: context)
    return owner
  }
  @Test func newRemoteIntentReturnsExactlyWhatColdReadWillReturn() async throws {
    let persistence = try await PersistenceActor.open(inMemory: true)
    let owner = try await owner(persistence)
    let drafts = DraftStore(persistence: persistence)
    let journal = UnsentPublicationStore(persistence: persistence)
    let content = UnsentContent.text(
      "SYNTHETIC remote", madeWithAI: true, paidPartnership: true, thread: ["SYNTHETIC child"])
    let draft = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "SYNTHETIC remote"), owner: owner)
    let receipt = UnsentPublication(
      owner: owner, draftID: draft.id, operation: .createScheduled(1_900_000_000), content: content,
      baselineIDs: ["00001"], auxiliary: true)
    let saved = try await journal.begin(receipt, draft: draft, owner: owner)
    let stored = try #require(try await drafts.drafts(owner: owner).drafts.first)
    #expect(saved == stored && stored.unsent?.content == content)
    var unknown = receipt
    unknown.phase = .unknown
    unknown.dispatched = true
    let updated = try await journal.update(unknown, owner: owner)
    #expect(try await drafts.drafts(owner: owner).drafts.first == updated)
    let released = try await journal.release(unknown, owner: owner)
    #expect(try await drafts.drafts(owner: owner).drafts.first == released)
    #expect(released.unsent?.content == content && released.unsent?.locksSending == false)
  }

  @Test func remoteBarrierRejectsPlainSavePublishAndDeleteAcrossStoreInstances() async throws {
    let persistence = try await PersistenceActor.open(inMemory: true)
    let owner = try await owner(persistence)
    let drafts = DraftStore(persistence: persistence)
    let other = DraftStore(persistence: persistence)
    let draft = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "SYNTHETIC protected"), owner: owner)
    let receipt = UnsentPublication(
      owner: owner, draftID: draft.id, operation: .createDraft, content: .text(draft.text),
      baselineIDs: [])
    let saved = try await UnsentPublicationStore(persistence: persistence).begin(
      receipt, draft: draft, owner: owner)
    await #expect(throws: (any Error).self) { try await other.save(saved, owner: owner) }
    await #expect(throws: (any Error).self) {
      try await other.beginPublication(saved, owner: owner)
    }
    await #expect(throws: (any Error).self) {
      try await other.delete(saved.id, revision: try #require(saved.revision), owner: owner)
    }
    #expect(try await drafts.drafts(owner: owner).drafts.first == saved)
  }
  @Test func corruptRowsAreKeptAndNeverRewrittenAsOrdinaryDrafts() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("unreadable.store")
    let persistence = try await PersistenceActor.open(url: url)
    let owner = try await owner(persistence)
    let container = try await PersistenceActor.makeContainer(url: url)
    let context = ModelContext(container)
    let corrupt = UUID()
    let revision = UUID()
    let corruptBytes = Data(
      #"{"target":{"newPost":{}},"text":"SYNTHETIC corrupt","attachments":[],"unsent":{"future":true}}"#
        .utf8)
    context.insert(
      DraftRecord(
        draftID: corrupt, accountKey: owner.id.storageKey, formatVersion: DraftRecord.draftFormat,
        payload: corruptBytes, updatedAt: Date(timeIntervalSince1970: 1_800_000_000),
        revision: revision))
    try context.save()
    let store = DraftStore(persistence: try await PersistenceActor.open(url: url))
    let batch = try await store.drafts(owner: owner)
    #expect(batch.drafts.isEmpty && batch.unreadable.count == 1)
    await #expect(throws: (any Error).self) {
      try await store.save(
        Draft(
          id: corrupt, owner: owner.id, target: .newPost, text: "SYNTHETIC replacement",
          revision: revision), owner: owner)
    }
    let reader = ModelContext(try await PersistenceActor.makeContainer(url: url))
    let rows = try reader.fetch(FetchDescriptor<DraftRecord>())
    #expect(rows.first { $0.draftID == corrupt }?.payload == corruptBytes)
  }
}
