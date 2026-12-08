import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftData
import Testing

@testable import RoostPersistence

extension PersistenceActor {
  fileprivate func publicationBytes(_ id: UUID) throws -> (Int, Data, UUID) {
    let row = try #require(try draftRow(id))
    return (row.formatVersion, row.payload, row.revision)
  }

  fileprivate func replacePublicationBytes(_ id: UUID, payload: Data) throws {
    let row = try #require(try draftRow(id))
    row.payload = payload
    try modelContext.save()
  }
}

private enum PublicationPayloadChange: Sendable, CaseIterable {
  case target, text, sourceID, sourcePath, sourceType, sourceBytes, description
  case mediaID, uploadBytes, sourceHash, uploadDescription
}

@MainActor struct DraftPublicationTests {
  @Test(arguments: [false, true])
  func communityMediaJournalCompletesOnlyThroughCommunityVerification(confirmed: Bool)
    async throws
  {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("offline-community-media", store: database)
    let store = DraftStore(persistence: database)
    let input = Draft(
      owner: owner.id,
      target: .community(
        CommunityDraftTarget(id: "opaque-community", name: "Local group", broadcast: true)),
      text: "A colour note 🐦", attachments: communityMediaAttachments())
    let saved = try await store.save(input, owner: owner)
    let receipt = try await store.beginPublication(
      saved, owner: owner, requiresCommunityVerification: true)
    #expect(receipt.communityVerification == .pending && receipt.mediaVerification == nil)
    let post = PostIdentity(postID: "opaque-community-media-post")
    try await store.confirmPublication(receipt, post: post, owner: owner)
    if confirmed { try await store.confirmCommunityVerification(receipt, owner: owner) }
    let stored = try #require(try await store.publication(for: saved.id, owner: owner))
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await store.confirmMediaVerification(stored, owner: owner)
    }
    if !confirmed { try await store.confirmCommunityVerification(stored, owner: owner) }
    let removed = try await store.completePublication(stored, owner: owner)
    #expect(removed.map(\.id) == input.attachments.map(\.id))
    #expect(try await store.drafts(owner: owner).drafts.isEmpty)
  }

  @Test func communityMediaKnownAndUnknownAttemptsSurviveDiskReopenWithCompleteIntent()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appendingPathComponent("community-media.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("offline-community-media-cold", store: database)
    let store = DraftStore(persistence: database)
    let target = CommunityDraftTarget(id: "opaque-community", name: "Local group", broadcast: true)
    let saved = try await store.save(
      Draft(
        owner: owner.id, target: .community(target), text: "Colour and motion 🐦",
        attachments: communityMediaAttachments()), owner: owner)
    let receipt = try await store.beginPublication(
      saved, owner: owner, requiresCommunityVerification: true)
    let reopened = try await PersistenceActor.open(url: url)
    let cold = DraftStore(persistence: reopened)
    #expect(try await cold.drafts(owner: owner).drafts == [saved])
    #expect(try await cold.publication(for: saved.id, owner: owner) == receipt)
    await #expect(throws: DraftPublicationError.uncertain) {
      try await cold.beginPublication(saved, owner: owner, requiresCommunityVerification: true)
    }
    var changed = saved
    changed.attachments.reverse()
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await cold.save(changed, owner: owner)
    }
    let post = PostIdentity(postID: "opaque-media-created")
    try await cold.confirmPublication(receipt, post: post, owner: owner)
    let known = try await PersistenceActor.open(url: url)
    let knownStore = DraftStore(persistence: known)
    #expect(try await knownStore.drafts(owner: owner).drafts == [saved])
    let ack = try #require(try await knownStore.publication(for: saved.id, owner: owner))
    #expect(
      ack.post == post && ack.communityVerification == .pending && ack.mediaVerification == nil)
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await knownStore.completePublication(ack, owner: owner)
    }
    try await knownStore.confirmCommunityVerification(ack, owner: owner)
    try await knownStore.completePublication(ack, owner: owner)
    #expect(try await knownStore.drafts(owner: owner).drafts.isEmpty)
  }

  private func communityMediaAttachments() -> [DraftAttachment] {
    (0..<3).map { index in
      let video = index == 1
      let alt = video ? nil : "Photo \(index) 🐦"
      return DraftAttachment(
        relativePath: "source-\(index)", contentType: video ? "video/mp4" : "image/png",
        byteCount: 1,
        upload: UploadedMedia(
          mediaID: "opaque-media-\(index)", byteCount: 1, sha256: String(repeating: "a", count: 64),
          uploadedAt: Date(), altText: alt.map { .confirmed($0) }), altText: alt)
    }
  }

  @Test(arguments: [false, true])
  func targetedMediaReceiptCannotBeEditedAndCompletesAfterVerification(quote: Bool)
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("targeted.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("offline-targeted-mixed", store: database)
    let store = DraftStore(persistence: database)
    let post = PostIdentity(postID: "opaque-parent")
    let media = ["image/png", "video/mp4"].enumerated().map { index, type in
      DraftAttachment(
        relativePath: "fixture-\(index)", contentType: type, byteCount: 10,
        upload: UploadedMedia(
          mediaID: "opaque-media-\(index)", byteCount: 10,
          sha256: String(repeating: "a", count: 64), uploadedAt: Date()))
    }
    let saved = try await store.save(
      Draft(
        owner: owner.id, target: quote ? .quote(post) : .reply(post),
        text: "A scene 🐦", attachments: media), owner: owner)
    let receipt = try await store.beginPublication(
      saved, owner: owner, requiresMediaVerification: true)
    #expect(receipt.mediaVerification == .pending)
    var edited = saved
    edited.target = .newPost
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await store.save(edited, owner: owner)
    }
    try await store.confirmPublication(
      receipt, post: PostIdentity(postID: "opaque-created"), owner: owner)
    let ack = try #require(try await store.publication(for: saved.id, owner: owner))
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await store.completePublication(ack, owner: owner)
    }
    let coldDatabase = try await PersistenceActor.open(url: url)
    let cold = DraftStore(persistence: coldDatabase)
    let current = AccountRef(id: owner.id, sessionGeneration: owner.sessionGeneration + 1)
    await cold.synchronize(current)
    let recovered = try #require(try await cold.publication(for: saved.id, owner: current))
    #expect(recovered.post == ack.post && recovered.mediaVerification == .pending)
    #expect(try await cold.drafts(owner: current).drafts.first?.target == saved.target)
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await cold.save(edited, owner: current)
    }
    try await cold.confirmMediaVerification(recovered, owner: current)
    try await cold.completePublication(recovered, owner: current)
    #expect(try await cold.drafts(owner: current).drafts.isEmpty)
  }

  @Test func communityAcknowledgementSurvivesColdReopenAndRequiresIndependentConfirmation()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("community.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("offline-community", store: database)
    let store = DraftStore(persistence: database)
    let target = CommunityDraftTarget(id: "opaque-community", name: "SwiftUI", broadcast: true)
    let saved = try await store.save(
      Draft(owner: owner.id, target: .community(target), text: "Labels matter. 🐦"), owner: owner)
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await store.beginPublication(saved, owner: owner)
    }
    #expect(try await store.publication(for: saved.id, owner: owner) == nil)
    let receipt = try await store.beginPublication(
      saved, owner: owner, requiresCommunityVerification: true)
    #expect(receipt.communityVerification == .pending && receipt.mediaVerification == nil)
    await #expect(throws: DraftPublicationError.uncertain) {
      try await store.beginPublication(saved, owner: owner, requiresCommunityVerification: true)
    }
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await store.confirmCommunityVerification(receipt, owner: owner)
    }
    let post = PostIdentity(postID: "opaque-community-post")
    try await store.confirmPublication(receipt, post: post, owner: owner)
    let coldDatabase = try await PersistenceActor.open(url: url)
    let cold = DraftStore(persistence: coldDatabase)
    let current = AccountRef(id: owner.id, sessionGeneration: owner.sessionGeneration + 1)
    await cold.synchronize(current)
    let ack = try #require(try await cold.publication(for: saved.id, owner: current))
    #expect(ack.post == post && ack.verificationPending)
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await cold.completePublication(ack, owner: current)
    }
    var changed = saved
    changed.target = .newPost
    changed.text = "A different destination."
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await cold.save(changed, owner: current)
    }
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await cold.confirmMediaVerification(ack, owner: current)
    }
    await #expect(throws: DraftError.superseded) {
      try await cold.confirmCommunityVerification(ack, owner: owner)
    }
    try await cold.confirmCommunityVerification(ack, owner: current)
    #expect(try await cold.publication(for: saved.id, owner: current)?.verificationPending == false)
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await cold.save(changed, owner: current)
    }
    try await cold.completePublication(ack, owner: current)
    #expect(try await cold.drafts(owner: current).drafts.isEmpty)
  }

  @Test func communityIntentRejectsUnsupportedShapes() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("offline-community-shapes", store: database)
    let store = DraftStore(persistence: database)
    let target = CommunityDraftTarget(id: "opaque-community", name: "SwiftUI", broadcast: true)
    let input = Draft(owner: owner.id, target: .community(target), text: "A preview.")
    var photo = input
    photo.attachments = [
      DraftAttachment(relativePath: "one.png", contentType: "image/png", byteCount: 1)
    ]
    var poll = input
    poll.poll = DraftPoll(choices: [], durationMinutes: 5)
    var unsupportedAudience = input
    unsupportedAudience.target = .community(
      CommunityDraftTarget(id: target.id, name: target.name, broadcast: false))
    for invalid in [poll, unsupportedAudience] {
      await #expect(throws: PersistenceError.corruptRecord) {
        try await store.save(invalid, owner: owner)
      }
    }
    // Partial community media remains editable on disk, but cannot claim a create until
    // the separately reviewed mixed shape has all uploaded media evidence.
    let partial = try await store.save(photo, owner: owner)
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await store.beginPublication(partial, owner: owner, requiresCommunityVerification: true)
    }
    try await store.delete(partial.id, revision: #require(partial.revision), owner: owner)
  }

  @Test func returningFromCommunityToOrdinaryKeepsMediaEditsAndProtectsUnknownDestinations()
    async throws
  {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("offline-community-return", store: database)
    let store = DraftStore(persistence: database)
    let target = CommunityDraftTarget(id: "opaque-community", name: "Same name", broadcast: true)
    var saved = try await store.save(
      Draft(owner: owner.id, target: .community(target), text: "A picture."), owner: owner)
    saved.target = .newPost
    saved.attachments = [
      DraftAttachment(
        relativePath: "one.png", contentType: "image/png", byteCount: 1,
        edit: DraftMediaEdit(
          sourceSHA256: String(repeating: "a", count: 64),
          operation: .photoCrop(
            MediaPhotoCrop(
              x: 0, y: 0, width: 0.5, height: 1, sourceWidth: 64, sourceHeight: 32,
              sourceOrientation: 1))))
    ]
    saved = try await store.save(saved, owner: owner)
    #expect(try await store.drafts(owner: owner).drafts == [saved])
    let receipt = try await store.beginPublication(saved, owner: owner)
    var retargeted = saved
    retargeted.target = .community(target)
    retargeted.attachments = []
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await store.save(retargeted, owner: owner)
    }
    #expect(try await store.publication(for: saved.id, owner: owner) == receipt)
  }

  @Test func mediaEditVersionAndUploadInvalidationSurviveColdReopenAndProtectTheJournal()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("edited.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("offline-edits", store: database)
    let store = DraftStore(persistence: database)
    let manifests = UploadManifestStore(persistence: database)
    var photo = DraftAttachment(
      relativePath: "photo.png", contentType: "image/png", byteCount: 64,
      upload: UploadedMedia(
        mediaID: "old-media", byteCount: 64, sha256: String(repeating: "a", count: 64),
        uploadedAt: Date()), altText: "A scene")
    var saved = try await store.save(
      Draft(owner: owner.id, target: .newPost, text: "A scene", attachments: [photo]), owner: owner)
    try await manifests.save(
      UploadManifest(
        task: photo.id, owner: owner, purpose: .post, mediaType: "image/png",
        category: "tweet_image", segmentBytes: 64,
        totalBytes: 64, sourceSHA256: String(repeating: "a", count: 64), stage: .finalizing,
        mediaID: "old-media", completedSegments: [0], finalized: true,
        confirmedProcessingState: .succeeded, createdAt: Date()))
    let edit = DraftMediaEdit(
      sourceSHA256: String(repeating: "b", count: 64),
      operation: .photoCrop(
        MediaPhotoCrop(
          x: 0.25, y: 0, width: 0.5, height: 1, sourceWidth: 64, sourceHeight: 32,
          sourceOrientation: 1)))
    photo.edit = edit
    var stale = saved
    stale.attachments = [photo]
    await #expect(throws: PersistenceError.corruptRecord) {
      try await store.save(stale, owner: owner)
    }
    #expect(try await manifests.manifest(task: photo.id, owner: owner) != nil)
    photo.upload = nil
    saved.attachments = [photo]
    saved = try await store.save(saved, owner: owner)
    #expect(try await manifests.manifest(task: photo.id, owner: owner) == nil)
    let cold = DraftStore(persistence: try await PersistenceActor.open(url: url))
    #expect(try await cold.drafts(owner: owner).drafts == [saved])
    let receipt = try await cold.beginPublication(saved, owner: owner)
    var different = saved
    different.attachments[0].edit = nil
    await #expect(throws: DraftError.changed) {
      try await cold.beginPublication(different, owner: owner)
    }
    await #expect(throws: DraftPublicationError.uncertain) {
      try await cold.beginPublication(saved, owner: owner)
    }
    #expect(try await cold.publication(for: saved.id, owner: owner) == receipt)
    let recovered = try await cold.acknowledgeUncertainPublication(
      saved.id, attempt: receipt.attempt, owner: owner)
    var undone = recovered
    undone.attachments[0].edit = nil
    let result = try await cold.save(undone, owner: owner)
    #expect(result.attachments[0].edit == nil && result.attachments[0].upload == nil)
  }
  private func install(_ id: String, store: PersistenceActor, generation: UInt64 = 1)
    async throws -> AccountRef
  {
    let account = AccountRef(id: AccountID(userID: id), sessionGeneration: generation)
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

  private func draft(_ owner: AccountRef) -> Draft {
    Draft(
      owner: owner.id, target: .reply(PostIdentity(postID: "synthetic-target")),
      text: "A synthetic draft. 🐦",
      attachments: [
        DraftAttachment(
          relativePath: "photo.jpg", contentType: "image/jpeg", byteCount: 12,
          upload: UploadedMedia(
            mediaID: "synthetic-media", byteCount: 12, sha256: "synthetic-source-digest",
            uploadedAt: Date(timeIntervalSince1970: 1_700_000_000),
            altText: .confirmed("A bird.")), altText: "A bird.")
      ], updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
  }

  private func pollDraft(_ owner: AccountRef) -> Draft {
    Draft(
      owner: owner.id, target: .newPost, text: "A synthetic question?",
      poll: DraftPoll(choices: [.init(label: "First"), .init(label: "Second")], durationMinutes: 5))
  }

  @Test(arguments: [false, true])
  func mixedMediaAcknowledgementNeedsDurableIndependentConfirmationAcrossRestart(edited: Bool)
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("mixed.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("offline-mixed", store: database)
    let store = DraftStore(persistence: database)
    var input = Draft(
      owner: owner.id, target: .newPost, text: "A blue gradient and a short clip.",
      attachments: [
        DraftAttachment(
          relativePath: "photo.png", contentType: "image/png", byteCount: 100,
          upload: UploadedMedia(
            mediaID: "photo", byteCount: 100, sha256: "photo-digest", uploadedAt: Date(),
            altText: .confirmed("Blue gradient"), category: "tweet_image"), altText: "Blue gradient"
        ),
        DraftAttachment(
          relativePath: "clip.mp4", contentType: "video/mp4", byteCount: 200,
          upload: UploadedMedia(
            mediaID: "video", byteCount: 200, sha256: "video-digest", uploadedAt: Date(),
            category: "amplify_video")),
      ])
    if edited {
      input.attachments[0].edit = DraftMediaEdit(
        sourceSHA256: String(repeating: "e", count: 64),
        operation: .photoCrop(
          MediaPhotoCrop(
            x: 0, y: 0, width: 0.5, height: 1,
            sourceWidth: 128, sourceHeight: 80, sourceOrientation: 1)))
    }
    let saved = try await store.save(input, owner: owner)
    let receipt = try await store.beginPublication(
      saved, owner: owner, requiresMediaVerification: true)
    #expect(receipt.post == nil && receipt.mediaVerification == .pending)
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await store.confirmMediaVerification(receipt, owner: owner)
    }
    var changed = saved
    changed.text = "Changed while the original may exist."
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await store.save(changed, owner: owner)
    }
    let post = PostIdentity(postID: "synthetic-mixed-post")
    try await store.confirmPublication(receipt, post: post, owner: owner)
    let coldDatabase = try await PersistenceActor.open(url: url)
    let cold = DraftStore(persistence: coldDatabase)
    let acknowledged = try #require(try await cold.publication(for: saved.id, owner: owner))
    #expect(acknowledged.post == post && acknowledged.mediaVerification == .pending)
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await cold.completePublication(acknowledged, owner: owner)
    }
    #expect(try await cold.drafts(owner: owner).drafts.first(where: { $0.id == saved.id }) == saved)
    try await cold.confirmMediaVerification(acknowledged, owner: owner)
    #expect(
      try await cold.publication(for: saved.id, owner: owner)?.mediaVerification == .confirmed)
    try await cold.completePublication(acknowledged, owner: owner)
    #expect(try await cold.drafts(owner: owner).drafts.isEmpty)
  }

  @Test func mixedJournalCannotBeRequestedForUnpreparedMediaOrAnOrdinaryReply() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("offline-mixed-refusal", store: database)
    let store = DraftStore(persistence: database)
    var input = draft(owner)
    input.target = .newPost
    input.attachments.append(
      DraftAttachment(relativePath: "clip.mp4", contentType: "video/mp4", byteCount: 100))
    let saved = try await store.save(input, owner: owner)
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await store.beginPublication(saved, owner: owner, requiresMediaVerification: true)
    }
    #expect(try await store.publication(for: saved.id, owner: owner) == nil)
    let reply = try await store.save(draft(owner), owner: owner)
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await store.beginPublication(reply, owner: owner, requiresMediaVerification: true)
    }
    #expect(try await store.publication(for: reply.id, owner: owner) == nil)
  }

  @Test func imageIntentReferencesSurviveReorderAndLastImageRemoval() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("offline-images", store: database)
    let store = DraftStore(persistence: database)
    var draft = pollDraft(owner)
    draft.poll?.imageIntent = true
    draft.poll?.choices[0].image = .init(
      relativePath: "first.png", contentType: "image/png", byteCount: 12)
    draft.poll?.choices[1].image = .init(
      relativePath: "second.png", contentType: "image/png", byteCount: 24)
    var saved = try await store.save(draft, owner: owner)
    let originalChoices = saved.poll?.choices.map(\.id)
    #expect(saved.allAttachments.count == 2)
    var reordered = saved
    reordered.poll?.choices.reverse()
    saved = try await store.save(reordered, owner: owner)
    #expect(saved.poll?.choices.map(\.id) == originalChoices?.reversed().map { $0 })
    #expect(
      try await store.drafts(owner: owner).drafts.first?.allAttachments == saved.allAttachments)
    var empty = saved
    for index in 0..<2 { empty.poll?.choices[index].image = nil }
    saved = try await store.save(empty, owner: owner)
    #expect(saved.poll?.isImagePoll == true && saved.allAttachments.isEmpty)
    #expect(try await store.drafts(owner: owner).drafts.first?.poll?.isImagePoll == true)
  }

  @Test func pollIntentAndUncertainJournalSurviveRestartAndAcknowledgement() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("poll.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("100001", store: database)
    let store = DraftStore(persistence: database)
    var incomplete = pollDraft(owner)
    incomplete.text = ""
    incomplete.poll?.choices[1].label = ""
    let saved = try await store.save(incomplete, owner: owner)
    let reopenedDatabase = try await PersistenceActor.open(url: url)
    let reopened = DraftStore(persistence: reopenedDatabase)
    #expect(try await reopened.drafts(owner: owner).drafts == [saved])
    var ready = saved
    ready.text = "Ready question?"
    ready.poll?.choices[1].label = "另一项 🐦"
    ready = try await reopened.save(ready, owner: owner)
    let receipt = try await reopened.beginPublication(ready, owner: owner)
    let lastDatabase = try await PersistenceActor.open(url: url)
    let last = DraftStore(persistence: lastDatabase)
    #expect(try await last.drafts(owner: owner).drafts == [ready])
    #expect(try await last.publication(for: ready.id, owner: owner) == receipt)
    var edited = ready
    edited.poll?.choices[0].label = "Edited while uncertain"
    edited = try await last.save(edited, owner: owner)
    await #expect(throws: DraftPublicationError.uncertain) {
      try await last.beginPublication(edited, owner: owner)
    }
    let acknowledged = try await last.acknowledgeUncertainPublication(
      edited.id, attempt: receipt.attempt, owner: owner)
    #expect(acknowledged.poll == edited.poll)
    #expect(acknowledged.poll?.choices.map(\.id) == saved.poll?.choices.map(\.id))
    let next = try await last.beginPublication(acknowledged, owner: owner)
    #expect(next.fingerprint != receipt.fingerprint)
    try await last.confirmPublication(next, post: PostIdentity(postID: "poll"), owner: owner)
    try await last.completePublication(next, owner: owner)
    #expect(try await last.drafts(owner: owner).drafts.isEmpty)
  }

  @Test(arguments: ["remove", "label", "identity", "order", "duration", "add"])
  func everyPollIntentChangeInvalidatesTheSavedPublicationPayload(change: String) async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("100001", store: database)
    let store = DraftStore(persistence: database)
    let saved = try await store.save(pollDraft(owner), owner: owner)
    var edited = saved
    switch change {
    case "remove": edited.poll = nil
    case "label": edited.poll?.choices[0].label = "Another label"
    case "identity": edited.poll?.choices[0] = .init(label: "First")
    case "order": edited.poll?.choices.reverse()
    case "duration": edited.poll?.durationMinutes = 60
    default: edited.poll?.choices.append(.init(label: "Third"))
    }
    await #expect(throws: DraftError.changed) {
      try await store.beginPublication(edited, owner: owner)
    }
    #expect(try await store.publication(for: saved.id, owner: owner) == nil)
    let receipt = try await store.beginPublication(saved, owner: owner)
    edited = try await store.save(edited, owner: owner)
    try await store.confirmPublication(
      receipt, post: PostIdentity(postID: "old-poll"), owner: owner)
    await #expect(throws: DraftError.changed) {
      try await store.completePublication(receipt, owner: owner)
    }
    #expect(try await store.drafts(owner: owner).drafts == [edited])
  }

  @Test func removingPollNeverAcknowledgesAnAttempt() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("100001", store: database)
    let store = DraftStore(persistence: database)
    var saved = try await store.save(pollDraft(owner), owner: owner)
    let receipt = try await store.beginPublication(saved, owner: owner)
    saved.poll = nil
    saved = try await store.save(saved, owner: owner)
    #expect(try await store.publication(for: saved.id, owner: owner) == receipt)
    saved = try await store.acknowledgeUncertainPublication(
      saved.id, attempt: receipt.attempt, owner: owner)
    #expect(saved.poll == nil)
    _ = try await store.beginPublication(saved, owner: owner)
  }

  @Test func absentPollKeepsTheCanonicalFingerprint() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("100001", store: database)
    let store = DraftStore(persistence: database)
    let saved = try await store.save(
      Draft(owner: owner.id, target: .newPost, text: "Legacy question"), owner: owner)
    let receipt = try await store.beginPublication(saved, owner: owner)
    // SHA-256 of the canonical JSON without a poll, calculated independently; saved receipts
    // compare against it.
    #expect(
      receipt.fingerprint == "bb418aa99d28d197628acaa7cb568481522ddb73a06db163cfc7dc27b8965fcf")
    let stored = try await database.publicationBytes(saved.id)
    let object = try #require(JSONSerialization.jsonObject(with: stored.1) as? [String: Any])
    #expect(object["poll"] == nil)
    try await store.confirmPublication(receipt, post: PostIdentity(postID: "legacy"), owner: owner)
    try await store.completePublication(receipt, owner: owner)
    #expect(try await store.drafts(owner: owner).drafts.isEmpty)
  }

  @Test func duplicateChoiceIdentitiesCannotOverwriteARecoverableDraft() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("100001", store: database)
    let store = DraftStore(persistence: database)
    let saved = try await store.save(pollDraft(owner), owner: owner)
    var edited = saved
    edited.poll?.choices = [
      try #require(saved.poll?.choices.first), try #require(saved.poll?.choices.first),
    ]
    await #expect(throws: PersistenceError.corruptRecord) {
      try await store.save(edited, owner: owner)
    }
    #expect(try await store.drafts(owner: owner).drafts == [saved])
    let malformed = DraftPayload(
      target: saved.target, text: saved.text, attachments: [], poll: edited.poll)
    let bytes = try JSONEncoder().encode(malformed)
    try await database.replacePublicationBytes(saved.id, payload: bytes)
    #expect(try await store.drafts(owner: owner).unreadable.map(\.id) == [saved.id])
    await #expect(throws: PersistenceError.corruptRecord) {
      try await store.save(saved, owner: owner)
    }
    #expect(try await database.publicationBytes(saved.id).1 == bytes)
  }

  private func replacing(
    _ receipt: DraftPublicationReceipt, attempt: UUID? = nil, owner: AccountRef? = nil,
    revision: UUID? = nil, fingerprint: String? = nil, post: PostIdentity? = nil
  ) -> DraftPublicationReceipt {
    DraftPublicationReceipt(
      attempt: attempt ?? receipt.attempt, owner: owner ?? receipt.owner,
      draftID: receipt.draftID, revision: revision ?? receipt.revision,
      fingerprint: fingerprint ?? receipt.fingerprint, post: post ?? receipt.post)
  }

  @Test func pendingAttemptSurvivesReopenAndRequiresExactExplicitAcknowledgement() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("publication.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("100001", store: database)
    let store = DraftStore(persistence: database)
    let saved = try await store.save(draft(owner), owner: owner)
    let receipt = try await store.beginPublication(saved, owner: owner)
    #expect(receipt.owner == owner && receipt.revision == saved.revision && receipt.post == nil)
    #expect(receipt.fingerprint.count == 64)

    let reopened = DraftStore(persistence: try await PersistenceActor.open(url: url))
    #expect(try await reopened.publication(for: saved.id, owner: owner) == receipt)
    await #expect(throws: DraftPublicationError.uncertain) {
      try await reopened.beginPublication(saved, owner: owner)
    }
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await reopened.completePublication(receipt, owner: owner)
    }
    await #expect(throws: DraftError.changed) {
      try await reopened.acknowledgeUncertainPublication(
        saved.id, attempt: UUID(), owner: owner)
    }
    var edited = saved
    edited.text = "Kept through uncertainty."
    edited = try await reopened.save(edited, owner: owner)
    #expect(try await reopened.publication(for: saved.id, owner: owner) == receipt)
    await #expect(throws: DraftPublicationError.uncertain) {
      try await reopened.beginPublication(edited, owner: owner)
    }
    let acknowledged = try await reopened.acknowledgeUncertainPublication(
      saved.id, attempt: receipt.attempt, owner: owner)
    #expect(acknowledged.revision != edited.revision && acknowledged.text == edited.text)
    #expect(try await reopened.publication(for: saved.id, owner: owner) == nil)
    let next = try await reopened.beginPublication(acknowledged, owner: owner)
    #expect(next.attempt != receipt.attempt && next.revision == acknowledged.revision)
    await #expect(throws: DraftError.changed) {
      try await reopened.confirmPublication(
        receipt, post: PostIdentity(postID: "late-post"), owner: owner)
    }
    await #expect(throws: DraftError.changed) {
      try await reopened.acknowledgeUncertainPublication(
        saved.id, attempt: receipt.attempt, owner: owner)
    }
    #expect(try await reopened.publication(for: saved.id, owner: owner) == next)
    let last = DraftStore(persistence: try await PersistenceActor.open(url: url))
    #expect(try await last.publication(for: saved.id, owner: owner) == next)
  }

  @Test func confirmedAttemptSurvivesReopenAndOriginalPendingReceiptCanComplete() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("confirmed.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("100001", store: database)
    let store = DraftStore(persistence: database)
    let saved = try await store.save(draft(owner), owner: owner)
    let receipt = try await store.beginPublication(saved, owner: owner)
    let post = PostIdentity(postID: "confirmed-post")
    try await store.confirmPublication(receipt, post: post, owner: owner)
    let reopened = DraftStore(persistence: try await PersistenceActor.open(url: url))
    let confirmed = try #require(try await reopened.publication(for: saved.id, owner: owner))
    #expect(confirmed == replacing(receipt, post: post))
    #expect(try await reopened.beginPublication(saved, owner: owner) == confirmed)
    try await reopened.confirmPublication(receipt, post: post, owner: owner)
    await #expect(throws: DraftError.changed) {
      try await reopened.confirmPublication(
        receipt, post: PostIdentity(postID: "another-post"), owner: owner)
    }
    await #expect(throws: DraftError.changed) {
      try await reopened.acknowledgeUncertainPublication(
        saved.id, attempt: receipt.attempt, owner: owner)
    }
    try await reopened.completePublication(receipt, owner: owner)
    #expect(try await reopened.drafts(owner: owner).drafts.isEmpty)
    #expect(try await reopened.publication(for: saved.id, owner: owner) == nil)
    try await reopened.completePublication(receipt, owner: owner)
  }

  @Test(arguments: [false, true])
  func ordinaryDeletionPreservesUncertaintyUntilAcknowledgementOrConfirmation(confirmed: Bool)
    async throws
  {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("100001", store: database)
    let store = DraftStore(persistence: database)
    let saved = try await store.save(draft(owner), owner: owner)
    let receipt = try await store.beginPublication(saved, owner: owner)
    let revision = try #require(saved.revision)
    await #expect(throws: DraftPublicationError.uncertain) {
      try await store.delete(saved.id, revision: revision, owner: owner)
    }
    #expect(try await store.publication(for: saved.id, owner: owner) == receipt)
    if confirmed {
      try await store.confirmPublication(
        receipt, post: PostIdentity(postID: "confirmed-post"), owner: owner)
      try await store.delete(saved.id, revision: revision, owner: owner)
    } else {
      let acknowledged = try await store.acknowledgeUncertainPublication(
        saved.id, attempt: receipt.attempt, owner: owner)
      try await store.delete(
        saved.id, revision: #require(acknowledged.revision), owner: owner)
    }
    #expect(try await store.drafts(owner: owner).drafts.isEmpty)
  }

  @Test func timestampChangesDoNotChangeFingerprintButEverySavedRevisionStillUsesCAS()
    async throws
  {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("100001", store: database)
    let store = DraftStore(persistence: database)
    let saved = try await store.save(draft(owner), owner: owner)
    var timestampOnly = saved
    timestampOnly.updatedAt = Date(timeIntervalSince1970: 1_900_000_000)
    let receipt = try await store.beginPublication(timestampOnly, owner: owner)
    let acknowledged = try await store.acknowledgeUncertainPublication(
      saved.id, attempt: receipt.attempt, owner: owner)
    let next = try await store.beginPublication(acknowledged, owner: owner)
    #expect(next.fingerprint == receipt.fingerprint)
    await #expect(throws: DraftError.changed) {
      try await store.beginPublication(saved, owner: owner)
    }
  }

  @Test(arguments: PublicationPayloadChange.allCases)
  fileprivate func unsavedPayloadChangesCannotBorrowASavedRevision(change: PublicationPayloadChange)
    async throws
  {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("100001", store: database)
    let store = DraftStore(persistence: database)
    let saved = try await store.save(draft(owner), owner: owner)
    var altered = saved
    let old = saved.attachments[0]
    let upload = try #require(old.upload)
    switch change {
    case .target: altered.target = .quote(PostIdentity(postID: "another-target"))
    case .text: altered.text += "changed"
    default:
      altered.attachments = [
        DraftAttachment(
          id: change == .sourceID ? UUID() : old.id,
          relativePath: change == .sourcePath ? "other.jpg" : old.relativePath,
          contentType: change == .sourceType ? "image/png" : old.contentType,
          byteCount: change == .sourceBytes ? 13 : old.byteCount,
          upload: UploadedMedia(
            mediaID: change == .mediaID ? "another-media" : upload.mediaID,
            byteCount: change == .uploadBytes ? 13 : upload.byteCount,
            sha256: change == .sourceHash ? "another-digest" : upload.sha256,
            uploadedAt: upload.uploadedAt,
            altText: change == .uploadDescription ? .pending("A bird.") : upload.altText),
          altText: change == .description ? "A lake." : old.altText)
      ]
    }
    await #expect(throws: DraftError.changed) {
      try await store.beginPublication(altered, owner: owner)
    }
    #expect(try await store.publication(for: saved.id, owner: owner) == nil)
    #expect(try await store.drafts(owner: owner).drafts == [saved])
  }

  @Test func editsKeepPendingAndConfirmedJournalsAndPreventCleanupOfNewText() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("100001", store: database)
    let store = DraftStore(persistence: database)
    let saved = try await store.save(draft(owner), owner: owner)
    let receipt = try await store.beginPublication(saved, owner: owner)
    var edited = saved
    edited.text = "Written while the remote request was in flight."
    edited = try await store.save(edited, owner: owner)
    #expect(try await store.publication(for: saved.id, owner: owner) == receipt)
    let post = PostIdentity(postID: "original-payload-post")
    try await store.confirmPublication(receipt, post: post, owner: owner)
    let confirmed = replacing(receipt, post: post)
    #expect(try await store.publication(for: saved.id, owner: owner) == confirmed)
    await #expect(throws: DraftError.changed) {
      try await store.completePublication(receipt, owner: owner)
    }
    edited.text += " More edits after confirmation."
    edited = try await store.save(edited, owner: owner)
    #expect(try await store.publication(for: saved.id, owner: owner) == confirmed)
    #expect(try await store.beginPublication(edited, owner: owner) == confirmed)
    #expect(try await store.drafts(owner: owner).drafts == [edited])
  }

  @Test func forgedAttemptsRevisionsFingerprintsAndOwnersCannotConfirmOrClean() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("100001", store: database)
    let other = try await install("100002", store: database)
    let store = DraftStore(persistence: database)
    let saved = try await store.save(draft(owner), owner: owner)
    let receipt = try await store.beginPublication(saved, owner: owner)
    let post = PostIdentity(postID: "confirmed-post")
    for forged in [
      replacing(receipt, attempt: UUID()), replacing(receipt, revision: UUID()),
      replacing(receipt, fingerprint: String(repeating: "a", count: 64)),
    ] {
      await #expect(throws: DraftError.changed) {
        try await store.confirmPublication(forged, post: post, owner: owner)
      }
      await #expect(throws: DraftError.changed) {
        try await store.completePublication(forged, owner: owner)
      }
    }
    await #expect(throws: DraftError.wrongOwner) {
      try await store.publication(for: saved.id, owner: other)
    }
    await #expect(throws: DraftError.wrongOwner) {
      try await store.beginPublication(saved, owner: other)
    }
    await #expect(throws: DraftError.wrongOwner) {
      try await store.confirmPublication(receipt, post: post, owner: other)
    }
    await #expect(throws: DraftError.wrongOwner) {
      try await store.completePublication(receipt, owner: other)
    }
    await #expect(throws: DraftError.wrongOwner) {
      try await store.acknowledgeUncertainPublication(
        saved.id, attempt: receipt.attempt, owner: other)
    }
    let replacement = AccountRef(id: owner.id, sessionGeneration: 2)
    await #expect(throws: DraftError.superseded) {
      try await store.confirmPublication(
        replacing(receipt, owner: replacement), post: post, owner: owner)
    }
    #expect(try await store.publication(for: saved.id, owner: owner) == receipt)
  }

  @Test func failedAttachmentCleanupKeepsConfirmedIdentityDurableAndNeverGrantsANewAttempt()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("cleanup.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("100001", store: database)
    let drafts = DraftStore(persistence: database)
    let uploads = UploadManifestStore(persistence: database)
    let saved = try await drafts.save(draft(owner), owner: owner)
    let receipt = try await drafts.beginPublication(saved, owner: owner)
    let post = PostIdentity(postID: "confirmed-before-cleanup")
    try await drafts.confirmPublication(receipt, post: post, owner: owner)
    let photo = try #require(saved.attachments.first)
    try await uploads.save(manifest(photo.id, owner: owner))
    let newer = AccountRef(id: owner.id, sessionGeneration: 2)
    _ = try await uploads.manifests(owner: newer)
    // The draft delete's attachment transaction is refused by the newer upload owner.
    await #expect(throws: UploadRecordError.superseded) {
      try await drafts.completePublication(receipt, owner: owner)
    }
    #expect(try await drafts.drafts(owner: owner).drafts == [saved])
    #expect(try await uploads.manifest(task: photo.id, owner: newer) != nil)
    let reopenedDatabase = try await PersistenceActor.open(url: url)
    let reopened = DraftStore(persistence: reopenedDatabase)
    #expect(try await reopened.beginPublication(saved, owner: owner).post == post)
    #expect(try await reopened.publication(for: saved.id, owner: owner)?.post == post)
    try await reopened.completePublication(receipt, owner: newer)
    #expect(try await reopened.drafts(owner: newer).drafts.isEmpty)
    #expect(
      try await UploadManifestStore(persistence: reopenedDatabase).manifests(owner: newer).isEmpty)
  }

  private func manifest(_ task: UUID, owner: AccountRef) -> UploadManifest {
    UploadManifest(
      task: task, owner: owner, purpose: .post, mediaType: "image/jpeg", category: "tweet_image",
      segmentBytes: 4096, totalBytes: 12, sourceSHA256: "synthetic-source-digest",
      mediaID: "synthetic-media", createdAt: Date(timeIntervalSince1970: 1_700_000_000))
  }

  @Test func choiceReferencesProtectSharedReceiptsUntilTheLastReferenceIsRemoved() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("offline-ref-owner", store: database)
    let drafts = DraftStore(persistence: database)
    let uploads = UploadManifestStore(persistence: database)
    let image = DraftAttachment(relativePath: "shared.png", contentType: "image/png", byteCount: 12)
    var first = pollDraft(owner)
    first.poll?.imageIntent = true
    first.poll?.choices[0].image = image
    first = try await drafts.save(first, owner: owner)
    var second = pollDraft(owner)
    second.poll?.imageIntent = true
    second.poll?.choices[1].image = image
    second = try await drafts.save(second, owner: owner)
    try await uploads.save(manifest(image.id, owner: owner))
    first.poll?.choices[0].image = nil
    _ = try await drafts.save(first, owner: owner)
    #expect(try await uploads.manifest(task: image.id, owner: owner) != nil)
    second.poll?.choices[1].image = nil
    _ = try await drafts.save(second, owner: owner)
    #expect(try await uploads.manifest(task: image.id, owner: owner) == nil)
  }

  @Test func formatThreeDraftsParticipateInSharedAttachmentCleanup() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("100001", store: database)
    let drafts = DraftStore(persistence: database)
    let uploads = UploadManifestStore(persistence: database)
    let first = try await drafts.save(draft(owner), owner: owner)
    var second = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "Second", attachments: first.attachments),
      owner: owner)
    let one = try await drafts.beginPublication(first, owner: owner)
    let two = try await drafts.beginPublication(second, owner: owner)
    let photo = try #require(first.attachments.first)
    try await uploads.save(manifest(photo.id, owner: owner))
    try await drafts.confirmPublication(one, post: PostIdentity(postID: "one"), owner: owner)
    try await drafts.completePublication(one, owner: owner)
    #expect(try await uploads.manifest(task: photo.id, owner: owner) != nil)
    second.attachments = []
    second = try await drafts.save(second, owner: owner)
    #expect(try await uploads.manifest(task: photo.id, owner: owner) == nil)
    #expect(try await drafts.publication(for: second.id, owner: owner) == two)
  }

  @Test(arguments: [false, true], [false, true])
  func accountRemovalDeletesDraftAndRejectsLatePublicationConfirmation(
    confirmed: Bool, hasPoll: Bool
  )
    async throws
  {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("100001", store: database)
    let other = try await install("100002", store: database)
    let drafts = DraftStore(persistence: database)
    let saved = try await drafts.save(hasPoll ? pollDraft(owner) : draft(owner), owner: owner)
    let kept = try await drafts.save(draft(other), owner: other)
    let receipt = try await drafts.beginPublication(saved, owner: owner)
    if confirmed {
      try await drafts.confirmPublication(receipt, post: PostIdentity(postID: "one"), owner: owner)
    }
    let row = try #require(
      try await database.loadAccounts().accounts.first { $0.registration.id == owner.id })
    let removal = try await database.beginRemoval(account: owner.id, expected: row.revision)
    await #expect(throws: DraftError.superseded) {
      try await drafts.publication(for: saved.id, owner: owner)
    }
    try await database.completeRemoval(account: owner.id, expected: removal.revision)
    #expect(try await drafts.drafts(owner: other).drafts == [kept])
    let returning = try await install("100001", store: database, generation: 2)
    #expect(try await drafts.drafts(owner: returning).drafts.isEmpty)
    await #expect(throws: DraftError.superseded) {
      try await drafts.confirmPublication(
        receipt, post: PostIdentity(postID: "late"), owner: returning)
    }
  }

  @Test func staleSessionIsRefusedEvenAfterGenerationMemoryIsLostOnReopen() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("generation.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("100001", store: database, generation: 2)
    let drafts = DraftStore(persistence: database)
    let saved = try await drafts.save(draft(owner), owner: owner)
    let receipt = try await drafts.beginPublication(saved, owner: owner)
    let reopened = DraftStore(persistence: try await PersistenceActor.open(url: url))
    let stale = AccountRef(id: owner.id, sessionGeneration: 1)
    await #expect(throws: DraftError.superseded) {
      try await reopened.publication(for: saved.id, owner: stale)
    }
    await #expect(throws: DraftError.superseded) {
      try await reopened.acknowledgeUncertainPublication(
        saved.id, attempt: receipt.attempt, owner: stale)
    }
    #expect(try await reopened.publication(for: saved.id, owner: owner) == receipt)
  }

  @Test(arguments: [false, true])
  func undecodableOrCorruptPublicationRowsAreNeverOverwrittenOrDeleted(corrupt: Bool)
    async throws
  {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("100001", store: database)
    let drafts = DraftStore(persistence: database)
    let saved = try await drafts.save(draft(owner), owner: owner)
    let receipt = try await drafts.beginPublication(saved, owner: owner)
    let bytes = Data(corrupt ? #"{"publication":false}"#.utf8 : #"{"future":true}"#.utf8)
    try await database.replacePublicationBytes(saved.id, payload: bytes)
    let batch = try await drafts.drafts(owner: owner)
    #expect(batch.drafts.isEmpty)
    #expect(batch.unreadable == [UnreadableDraft(id: saved.id, owner: owner.id)])
    await #expect(throws: (any Error).self) { try await drafts.save(saved, owner: owner) }
    await #expect(throws: (any Error).self) {
      try await drafts.delete(saved.id, revision: #require(saved.revision), owner: owner)
    }
    await #expect(throws: (any Error).self) {
      try await drafts.publication(for: saved.id, owner: owner)
    }
    await #expect(throws: (any Error).self) {
      try await drafts.beginPublication(saved, owner: owner)
    }
    await #expect(throws: (any Error).self) {
      try await drafts.confirmPublication(receipt, post: PostIdentity(postID: "one"), owner: owner)
    }
    await #expect(throws: (any Error).self) {
      try await drafts.acknowledgeUncertainPublication(
        saved.id, attempt: receipt.attempt, owner: owner)
    }
    await #expect(throws: (any Error).self) {
      try await drafts.completePublication(receipt, owner: owner)
    }
    let after = try await database.publicationBytes(saved.id)
    #expect(after.1 == bytes && after.2 == saved.revision)
  }

  @Test func matchingRevisionWithAlteredStoredPayloadCannotBeDeletedByConfirmation() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("100001", store: database)
    let drafts = DraftStore(persistence: database)
    let saved = try await drafts.save(draft(owner), owner: owner)
    let receipt = try await drafts.beginPublication(saved, owner: owner)
    try await drafts.confirmPublication(receipt, post: PostIdentity(postID: "one"), owner: owner)
    let confirmed = try #require(try await drafts.publication(for: saved.id, owner: owner))
    let changed = DraftPayload(
      target: saved.target, text: "Different body under the same revision",
      attachments: saved.attachments, publication: confirmed)
    try await database.replacePublicationBytes(
      saved.id, payload: JSONEncoder().encode(changed))
    await #expect(throws: DraftError.changed) {
      try await drafts.completePublication(receipt, owner: owner)
    }
    #expect(try await drafts.publication(for: saved.id, owner: owner) == confirmed)
    #expect(try await drafts.drafts(owner: owner).drafts.first?.text == changed.text)
  }

  @Test func concurrentBeginsGrantExactlyOneNewAttempt() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("100001", store: database)
    let drafts = DraftStore(persistence: database)
    let saved = try await drafts.save(draft(owner), owner: owner)
    @Sendable func begin() async throws -> DraftPublicationReceipt? {
      do {
        return try await drafts.beginPublication(saved, owner: owner)
      } catch DraftPublicationError.uncertain { return nil }
    }
    async let first = begin()
    async let second = begin()
    let results = try await [first, second].compactMap { $0 }
    #expect(results.count == 1)
    #expect(try await drafts.publication(for: saved.id, owner: owner) == results.first)
  }
}
