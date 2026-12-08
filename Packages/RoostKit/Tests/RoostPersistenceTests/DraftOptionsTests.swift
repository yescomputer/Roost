import Foundation
import RoostDomain
import RoostIdentity
import SwiftData
import Testing

@testable import RoostPersistence

struct DraftOptionsTests {
  @Test @MainActor func optionsAndWarningsPersistAndPayloadsWithoutOptionsKeepDefaults()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("drafts.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("100101", store: database)
    let store = DraftStore(persistence: database)
    var draft = Draft(
      owner: owner.id, target: .reply(PostIdentity(postID: "synthetic-parent")),
      text: "Options draft",
      attachments: [
        DraftAttachment(
          relativePath: "attachments/a.jpg", contentType: "image/jpeg", byteCount: 12,
          warnings: [.other, .adultContent])
      ],
      options: DraftPostOptions(reply: .network, madeWithAI: true, paidPartnership: true))
    draft = try await store.save(draft, owner: owner)
    let reopened = DraftStore(persistence: try await PersistenceActor.open(url: url))
    let loaded = try #require(try await reopened.drafts(owner: owner).drafts.first)
    #expect(loaded.options == draft.options)
    #expect(loaded.attachments[0].sensitiveWarnings == [.adultContent, .other])

    // An options edit becomes a new revision and keeps the warnings.
    var edited = loaded
    edited.options.reply = .verified
    edited.updatedAt = Date()
    let saved = try await reopened.save(edited, owner: owner)
    #expect(saved.revision != loaded.revision)
    #expect(
      try await DraftStore(persistence: PersistenceActor.open(url: url))
        .drafts(owner: owner).drafts.first?.options.reply == .verified)

    // A payload without options decodes with the safe defaults.
    let legacyID = UUID()
    let legacy = try JSONEncoder().encode(
      DraftPayload(target: .newPost, text: "legacy", attachments: []))
    let context = ModelContext(try await PersistenceActor.makeContainer(url: url))
    context.insert(
      DraftRecord(
        draftID: legacyID, accountKey: owner.id.storageKey, formatVersion: 2, payload: legacy,
        updatedAt: Date(), revision: UUID()))
    try context.save()
    let both = try await DraftStore(persistence: PersistenceActor.open(url: url))
      .drafts(owner: owner).drafts
    #expect(both.first { $0.id == legacyID }?.options == .default)
    #expect(both.first { $0.id == legacyID }?.attachments.isEmpty == true)
  }

  @Test func optionsArePartOfThePublicationFingerprint() throws {
    func fingerprint(_ options: DraftPostOptions, warning: [MediaSensitiveWarning] = [])
      throws -> String
    {
      try DraftPayload(
        target: .newPost, text: "same",
        attachments: [
          DraftAttachment(
            relativePath: "a.jpg", contentType: "image/jpeg", byteCount: 1,
            warnings: warning)
        ], options: options
      ).publicationFingerprint()
    }
    let plain = try fingerprint(.default)
    #expect(try fingerprint(.init(reply: .network)) != plain)
    #expect(try fingerprint(.init(madeWithAI: true)) != plain)
    #expect(try fingerprint(.default, warning: [.adultContent]) != plain)
  }

  @Test @MainActor func receiptKeepsTheGrantedOptionsAndRejectsADifferentSet() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("drafts.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("100102", store: database)
    let store = DraftStore(persistence: database)
    let options = DraftPostOptions(reply: .mentioned, madeWithAI: true, paidPartnership: false)
    let draft = try await store.save(
      Draft(owner: owner.id, target: .newPost, text: "Receipt", options: options), owner: owner)
    let receipt = try await store.beginPublication(draft, owner: owner)
    #expect(receipt.options == options)
    let stored = try #require(try await store.publication(for: draft.id, owner: owner))
    #expect(stored.options == options && stored.matchesAttempt(receipt))
    let acknowledged = try await store.acknowledgeUncertainPublication(
      draft.id, attempt: receipt.attempt, owner: owner)
    #expect(acknowledged.options == options)
    let after = try #require(
      try await store.drafts(owner: owner).drafts.first { $0.id == draft.id })
    #expect(after.options == options)
    var different = receipt
    different = DraftPublicationReceipt(
      attempt: receipt.attempt, owner: receipt.owner, draftID: receipt.draftID,
      revision: receipt.revision, fingerprint: receipt.fingerprint,
      options: DraftPostOptions(reply: .verified))
    #expect(!stored.matchesAttempt(different))
  }

  private func install(_ id: String, store: PersistenceActor) async throws -> AccountRef {
    let account = AccountRef(id: AccountID(userID: id), sessionGeneration: 1)
    let context = UUID()
    try await store.beginLogin(account: account.id, contextID: context)
    try await store.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: account.id, loginContextID: context),
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await store.commitLogin(contextID: context)
    try await store.finishLoginCleanup(contextID: context)
    return account
  }

  @Test @MainActor func mixedMediaThreadReceiptWithWarningReadsBack() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("drafts.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("100103", store: database)
    let threads = ThreadDraftStore(persistence: database)
    func upload(_ id: String) -> UploadedMedia {
      UploadedMedia(
        mediaID: id, byteCount: 1, sha256: String(repeating: "a", count: 64),
        uploadedAt: Date())
    }
    var photo = DraftAttachment(
      relativePath: "attachments/photo.png", contentType: "image/png", byteCount: 1,
      upload: upload("synthetic-photo"), warnings: [.adultContent])
    photo.upload?.warning = .confirmed([.adultContent])
    let video = DraftAttachment(
      relativePath: "attachments/video.mp4", contentType: "video/mp4", byteCount: 1,
      upload: upload("synthetic-video"))
    let first = Draft(
      owner: owner.id, target: .newPost, text: "Synthetic mixed root",
      attachments: [video, photo])
    let group = try await threads.save(
      ThreadDraft(
        id: UUID(), owner: owner.id,
        items: [first, Draft(owner: owner.id, target: .newPost, text: "Synthetic next")]),
      owner: owner)
    let grant = try await threads.begin(group, owner: owner)
    let item = try #require(try await threads.prepareNext(grant, owner: owner))
    _ = try await threads.beginPublication(
      item, grant: grant, owner: owner, requiresMediaVerification: true)
    let read = try await threads.read(group.id, owner: owner)
    #expect(read.items[0].attachments[0].upload?.mediaID == "synthetic-video")
    #expect(read.items[0].attachments[1].sensitiveWarnings == [.adultContent])
    await threads.end(grant)
  }

  @Test @MainActor func threadChildOptionsSurviveTheStoredRow() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("drafts.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("100104", store: database)
    let threads = ThreadDraftStore(persistence: database)
    let child = Draft(
      owner: owner.id, target: .newPost, text: "SYNTHETIC later",
      options: DraftPostOptions(reply: .network, madeWithAI: true))
    let group = try await threads.save(
      ThreadDraft(
        owner: owner.id,
        items: [Draft(owner: owner.id, target: .newPost, text: "SYNTHETIC root"), child]),
      owner: owner)
    let check = ModelContext(try await PersistenceActor.makeContainer(url: url))
    let row = try #require(
      try check.fetch(FetchDescriptor<DraftRecord>()).first {
        $0.draftID == child.id
      })
    #expect(row.formatVersion == DraftRecord.draftFormat)
    #expect(try await threads.read(group.id, owner: owner).items[1].options == child.options)
  }

}
