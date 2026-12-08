import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostProtocol
import Testing

@testable import RoostUI

private actor DisclosureStub: ContentDisclosureManaging {
  private(set) var writes = 0
  private(set) var reads = 0
  private var value: ContentDisclosure
  private var wait: CheckedContinuation<Void, Never>?
  let held: Bool
  let fail: Bool
  init(_ value: ContentDisclosure, held: Bool = false, fail: Bool = false) {
    self.value = value
    self.held = held
    self.fail = fail
  }
  func refreshDisclosure(_ target: PostManagementTarget) -> DisclosureSnapshot {
    reads += 1
    return DisclosureSnapshot(target: target, disclosure: value)
  }
  func changeDisclosure(_ desired: ContentDisclosure, target: PostManagementTarget) async throws
    -> DisclosureSnapshot
  {
    writes += 1
    if held { await withCheckedContinuation { wait = $0 } }
    if fail { throw PostManagementError.unconfirmed }
    value = ContentDisclosure(
      paidPromotion: desired.paidPromotion, aiGeneratedMedia: desired.aiGeneratedMedia,
      aiDetectionSource: desired.aiGeneratedMedia ? "UserDeclared" : nil)
    return DisclosureSnapshot(target: target, disclosure: value)
  }
  func finish() {
    wait?.resume()
    wait = nil
  }
}

private actor CategorizedDisclosureStub: ContentDisclosureManaging {
  let error: PostManagementError
  init(_ error: PostManagementError) { self.error = error }
  private var value = ContentDisclosure(paidPromotion: false, aiGeneratedMedia: false)
  func refreshDisclosure(_ target: PostManagementTarget) -> DisclosureSnapshot {
    DisclosureSnapshot(target: target, disclosure: value)
  }
  func changeDisclosure(_ desired: ContentDisclosure, target: PostManagementTarget) async throws
    -> DisclosureSnapshot
  {
    throw error
  }
}

@MainActor struct PostDisclosureModelTests {
  private let owner = AccountRef(id: AccountID(userID: "owner"), sessionGeneration: 1)
  private var target: PostManagementTarget {
    PostManagementTarget(owner: owner, post: PostIdentity(postID: "post"))
  }

  @Test(arguments: [nil, "AutomatedDetection", "SYNTHETIC-future-source"] as [String?])
  func detectedOrUnattributedAILabelsRemainReadableWithoutSubmittingReplacementWrites(
    source: String?
  ) async {
    let value = ContentDisclosure(
      paidPromotion: true, aiGeneratedMedia: true, aiDetectionSource: source)
    let stub = DisclosureStub(value)
    let model = PostDisclosureModel(manager: stub, owner: owner)
    await model.refresh(target)
    #expect(model.values[target.post]?.disclosure == value)
    #expect(
      await !model.change(.init(paidPromotion: false, aiGeneratedMedia: true), target: target))
    #expect(
      await !model.change(.init(paidPromotion: false, aiGeneratedMedia: false), target: target))
    #expect(await stub.writes == 0)
    #expect(model.values[target.post]?.disclosure == value && model.failed.isEmpty)
  }

  @Test func writeNeedsAFreshValueAndIsConfirmedByTheManagerRead() async {
    let stub = DisclosureStub(.init(paidPromotion: true, aiGeneratedMedia: false))
    let model = PostDisclosureModel(manager: stub, owner: owner)
    #expect(
      await !model.change(.init(paidPromotion: false, aiGeneratedMedia: true), target: target))
    #expect(await stub.writes == 0)
    await model.refresh(target)
    #expect(model.values[target.post]?.disclosure.paidPromotion == true)
    #expect(
      await model.change(
        .init(paidPromotion: false, aiGeneratedMedia: true), target: target))
    #expect(model.values[target.post]?.disclosure.aiGeneratedMedia == true)
    #expect(await stub.writes == 1)
  }

  @Test func anUnknownFailureKeepsTheValueAndRequiresAnotherRead() async {
    let stub = DisclosureStub(.init(paidPromotion: false, aiGeneratedMedia: false), fail: true)
    let model = PostDisclosureModel(manager: stub, owner: owner)
    await model.refresh(target)
    #expect(
      await !model.change(.init(paidPromotion: true, aiGeneratedMedia: false), target: target))
    #expect(model.failed.contains(target.post) && model.values[target.post] != nil)
    #expect(
      await !model.change(.init(paidPromotion: true, aiGeneratedMedia: false), target: target))
    #expect(await stub.writes == 1)
    await model.refresh(target)
    #expect(!model.failed.contains(target.post))
  }

  @Test(arguments: [
    PostManagementError.refused(496), .refused(403), .unknown, .network, .unavailable,
  ])
  func failureCategoriesSurviveTheModel(_ error: PostManagementError) async {
    let model = PostDisclosureModel(manager: CategorizedDisclosureStub(error), owner: owner)
    await model.refresh(target)
    #expect(
      await !model.change(
        .init(paidPromotion: true, aiGeneratedMedia: false), target: target))
    #expect(model.failure(for: target.post) == error.failure)
  }

  @Test func switchingAccountsAndDuplicateTapsRejectLateResults() async {
    let stub = DisclosureStub(.init(paidPromotion: false, aiGeneratedMedia: false), held: true)
    let model = PostDisclosureModel(manager: stub, owner: owner)
    await model.refresh(target)
    let task = Task {
      await model.change(.init(paidPromotion: true, aiGeneratedMedia: false), target: target)
    }
    for _ in 0..<200 where await stub.writes == 0 { await Task.yield() }
    #expect(await !model.change(.init(paidPromotion: true, aiGeneratedMedia: true), target: target))
    model.invalidate()
    await stub.finish()
    #expect(await !task.value)
    #expect(model.values.isEmpty && model.pending.isEmpty && model.failed.isEmpty)
    #expect(await stub.writes == 1)
  }
}

@MainActor struct ComposerOptionsModelTests {
  private func setup(_ draft: Draft? = nil) async throws -> (ComposerModel, URL, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let databaseURL = root.appendingPathComponent("drafts.store")
    let database = try await PersistenceActor.open(url: databaseURL)
    let account = AccountRef(id: AccountID(userID: "100201"), sessionGeneration: 1)
    let context = UUID()
    try await database.beginLogin(account: account.id, contextID: context)
    try await database.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: account.id, loginContextID: context),
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await database.commitLogin(contextID: context)
    try await database.finishLoginCleanup(contextID: context)
    return (
      ComposerModel(
        owner: account, draft: draft, drafts: DraftStore(persistence: database),
        attachments: AttachmentStore(root: root)), root, databaseURL
    )
  }

  @Test func choicesSaveReopenAndLockForUnobservedContexts() async throws {
    let (model, root, databaseURL) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(model.options == .default && model.creationOptionsSupported)
    model.text = "Options post"
    model.setReplyAudience(.network)
    model.setMadeWithAI(true)
    model.setPaidPartnership(true)
    #expect(
      model.options
        == DraftPostOptions(
          reply: .network, madeWithAI: true, paidPartnership: true))
    #expect(await model.save())
    let saved = model.draft
    let reopened = ComposerModel(
      owner: model.owner, draft: saved,
      drafts: DraftStore(persistence: try await PersistenceActor.open(url: databaseURL)),
      attachments: AttachmentStore(root: root))
    #expect(reopened.options == model.options && !reopened.edited)
    // A later thread item, a poll and mixed media did not observe these options.
    let child = Draft(
      owner: model.owner.id, target: .newPost, text: "child",
      threadID: UUID(), options: model.options)
    let (childModel, childRoot, _) = try await setup(child)
    defer { try? FileManager.default.removeItem(at: childRoot) }
    #expect(!childModel.canChangeOptions && !childModel.creationOptionsSupported)
    let (rootModel, rootRoot, _) = try await setup(
      Draft(owner: model.owner.id, target: .newPost, text: "root", threadID: UUID()))
    defer { try? FileManager.default.removeItem(at: rootRoot) }
    #expect(rootModel.allowsThreadRootOptions == false)
    #expect(!rootModel.canChangeOptions)
  }

  @Test func replyAudienceReasonMatchesEachContext() async throws {
    let (plain, plainRoot, _) = try await setup()
    defer { try? FileManager.default.removeItem(at: plainRoot) }
    #expect(plain.replyAudienceAvailability == ComposerModel.ReplyAudienceAvailability.available)
    let (reply, replyRoot, _) = try await setup(
      Draft(
        owner: AccountID(userID: "100201"),
        target: .reply(PostIdentity(postID: "synthetic-parent")), text: "reply"))
    defer { try? FileManager.default.removeItem(at: replyRoot) }
    #expect(reply.replyAudienceAvailability == ComposerModel.ReplyAudienceAvailability.reply)
    let mixed = [
      DraftAttachment(relativePath: "a.png", contentType: "image/png", byteCount: 1),
      DraftAttachment(relativePath: "b.mp4", contentType: "video/mp4", byteCount: 1),
    ]
    let (mixedModel, mixedRoot, _) = try await setup(
      Draft(
        owner: AccountID(userID: "100201"), target: .newPost, text: "mixed",
        attachments: mixed))
    defer { try? FileManager.default.removeItem(at: mixedRoot) }
    #expect(
      mixedModel.replyAudienceAvailability == ComposerModel.ReplyAudienceAvailability.unsupported)
    let (pollModel, pollRoot, _) = try await setup(
      Draft(
        owner: AccountID(userID: "100201"), target: .newPost, text: "poll",
        poll: DraftPoll(choices: [.init(label: "One"), .init(label: "Two")], durationMinutes: 5)))
    defer { try? FileManager.default.removeItem(at: pollRoot) }
    #expect(
      pollModel.replyAudienceAvailability == ComposerModel.ReplyAudienceAvailability.unsupported)
  }

  @Test func repliesKeepDisclosuresButNotAChosenReplyAudience() async throws {
    let (model, root, _) = try await setup(
      Draft(
        owner: AccountID(userID: "100201"),
        target: .reply(PostIdentity(postID: "synthetic-parent")), text: "reply"))
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(!model.replyAudienceSupported && model.canChangeDisclosures)
    #expect(!model.canChangeOptions)
    #expect(!model.canChangeReplyAudience && !model.replyAudienceControlVisible)
    model.setReplyAudience(.network)
    #expect(model.options.reply == .everyone)
    model.setMadeWithAI(true)
    #expect(model.options.madeWithAI)
    model.setReplyAudience(.verified)
    #expect(model.options.reply == .everyone)
  }

  @Test func clearingAWarningDropsTheStaleUploadSoTheDraftCanSave() async throws {
    var photo = DraftAttachment(
      relativePath: "attachments/a.jpg", contentType: "image/jpeg", byteCount: 12,
      warnings: [.adultContent])
    photo.upload = UploadedMedia(
      mediaID: "synthetic-media", byteCount: 12, sha256: String(repeating: "a", count: 64),
      uploadedAt: Date(), altText: .confirmed("A bridge"),
      warning: .pending([.adultContent]))
    let (model, root, _) = try await setup(
      Draft(
        owner: AccountID(userID: "100201"), target: .newPost, text: "photo",
        attachments: [photo]))
    defer { try? FileManager.default.removeItem(at: root) }
    model.setWarnings([], for: photo.id)
    #expect(model.attachments[0].upload == nil)
    #expect(await model.save())
  }

  @Test func warningsArePerAttachmentAndBlockedWithAdisclosurePoll() async throws {
    let attachments = [
      DraftAttachment(
        relativePath: "attachments/a.jpg", contentType: "image/jpeg", byteCount: 12)
    ]
    let (model, root, _) = try await setup(
      Draft(
        owner: AccountID(userID: "100201"), target: .newPost, text: "photo",
        attachments: attachments))
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(model.owner.id == AccountID(userID: "100201"))
    model.setWarnings([.other, .adultContent], for: attachments[0].id)
    #expect(model.attachments[0].sensitiveWarnings == [.adultContent, .other])
    model.setReplyAudience(.network)
    #expect(!model.canAddPoll)
    model.setWarnings([], for: attachments[0].id)
    #expect(model.attachments[0].sensitiveWarnings.isEmpty)
  }
}
