import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostProtocol
import Testing

@testable import RoostApplication
@testable import RoostLive
@testable import RoostPlatform
@testable import RoostSynthetic

private actor CommunityTestFlow: PostCreating {
  nonisolated var capabilities: PostCreationCapabilities { [.standard, .community] }
  let ledger: SyntheticThreadPosts
  let synthetic: SyntheticPostPublisher
  private(set) var headers = 0
  private(set) var creates = 0
  private(set) var reads = 0
  private var nonMember = false
  private var loseResponse = false
  private var failRead = false
  private var beforeClaim: (@Sendable () async throws -> Void)?
  private var afterCreate: (@Sendable () async throws -> Void)?
  init(root: URL) throws {
    ledger = try SyntheticThreadPosts(root: root)
    synthetic = SyntheticPostPublisher(writes: SyntheticWrites(), threads: ledger)
  }
  func configure(
    nonMember: Bool = false, lost: Bool = false, read: Bool = false,
    beforeClaim: (@Sendable () async throws -> Void)? = nil,
    afterCreate: (@Sendable () async throws -> Void)? = nil
  ) {
    self.nonMember = nonMember
    loseResponse = lost
    failRead = read
    self.beforeClaim = beforeClaim
    self.afterCreate = afterCreate
  }
  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    guard case .community(let text, let target) = request else {
      Issue.record("A community draft must never call ordinary CreateTweet")
      throw PublishingError.unavailable
    }
    return try await createCommunityPost(
      text: text, target: target, owner: owner, beforeSend: beforeSend, onDispatched: onDispatched)
  }
  func readCommunity(_ id: String, owner: AccountRef) async throws -> CommunityPostingContext {
    headers += 1
    let context = try await synthetic.readCommunity(id, owner: owner)
    return CommunityPostingContext(
      owner: owner, community: context.community,
      membershipIsConfirmed: !nonMember && context.membershipIsConfirmed)
  }
  func createCommunityPost(
    text: String, target: CommunityDraftTarget, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: (@Sendable () -> Void)?
  ) async throws -> PostIdentity {
    let fresh = try await readCommunity(target.id, owner: owner)
    guard fresh.membershipIsConfirmed else { throw CommunityPostingError.membershipChanged }
    try await beforeClaim?()
    try await beforeSend()
    creates += 1
    // The real sender signals the hand-off; the stub must too, or a lost response would look
    // like a pre-write failure.
    onDispatched?()
    let post = try await ledger.createCommunity(text: text, target: target, owner: owner)
    try await afterCreate?()
    if loseResponse { throw URLError(.timedOut) }
    return post
  }

  func createCommunityPost(
    text: String, target: CommunityDraftTarget, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void
  ) async throws -> PostIdentity {
    try await createCommunityPost(
      text: text, target: target, owner: owner, beforeSend: beforeSend, onDispatched: nil)
  }
  func verifyCommunityPost(
    _ post: PostIdentity, text: String, target: CommunityDraftTarget, owner: AccountRef
  ) async throws {
    reads += 1
    if failRead { throw URLError(.timedOut) }
    let detail = try await ledger.detail(post, owner: owner)
    guard CommunityPostIntent.matches(detail, post: post, text: text, target: target, owner: owner)
    else { throw CommunityPostingError.unconfirmed }
  }
}

@MainActor struct CommunityPublishingTests {
  private struct Fixture {
    let owner: AccountRef
    let database: PersistenceActor
    let drafts: DraftStore
    let attachments: AttachmentStore
    let draft: Draft
    let root: URL
    func coordinator(
      _ flow: CommunityTestFlow, publisher: (any PostCreating)? = nil
    ) throws -> PublishCoordinator {
      PublishCoordinator(
        drafts: drafts, attachments: attachments,
        uploader: MediaUploader(
          commands: SyntheticUploadCommands(), policy: try ProcessingWaitPolicy(),
          scratch: root.appendingPathComponent("segments")),
        publisher: publisher
          ?? PublishingPostDecorator(base: flow, capabilities: [.standard, .community]),
        category: { _, _ in
          Issue.record("A community post cannot upload media")
          return nil
        })
    }
  }
  private func setup() async throws -> Fixture {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = AccountRef(id: AccountID(userID: "synthetic-community-owner"), sessionGeneration: 1)
    let login = UUID()
    try await database.beginLogin(account: owner.id, contextID: login)
    try await database.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: owner.id, loginContextID: login),
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await database.commitLogin(contextID: login)
    try await database.finishLoginCleanup(contextID: login)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let store = DraftStore(persistence: database)
    let draft = try await store.save(
      Draft(
        owner: owner.id,
        target: .community(
          CommunityDraftTarget(id: "600001", name: "Synthetic Community", broadcast: true)),
        text: "A useful accessibility check."), owner: owner)
    return Fixture(
      owner: owner, database: database, drafts: store, attachments: AttachmentStore(root: root),
      draft: draft, root: root)
  }
  private func final(_ coordinator: PublishCoordinator, _ fixture: Fixture) async throws
    -> PublishTaskSnapshot
  {
    for await values in await coordinator.updates(owner: fixture.owner) {
      if let value = values.first(where: { $0.id == fixture.draft.id }), !value.phase.isRunning {
        return value
      }
    }
    throw CancellationError()
  }
  @Test func unregisteredCommunityCapabilityCannotFallBackToOrdinaryCreate() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try CommunityTestFlow(root: f.root)
    let coordinator = try f.coordinator(
      flow, publisher: PublishingPostDecorator(base: flow, capabilities: [.standard]))
    await #expect(throws: PublishFailure(stage: .preparing, draft: f.draft)) {
      try await coordinator.publish(f.draft, owner: f.owner)
    }
    #expect(await flow.headers == 0)
    #expect(await flow.creates == 0)
    #expect(await flow.reads == 0)
    #expect(try await f.drafts.publication(for: f.draft.id, owner: f.owner) == nil)
    #expect(try await f.drafts.drafts(owner: f.owner).drafts == [f.draft])
  }

  @Test func aSingleCreateIsFollowedByIndependentConfirmationAndDraftCleanup() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try CommunityTestFlow(root: f.root)
    let coordinator = try f.coordinator(flow)
    _ = try await coordinator.start(f.draft, owner: f.owner)
    let result = try await final(coordinator, f)
    guard case .completed = result.phase else {
      Issue.record("Community detail must confirm before completion")
      return
    }
    #expect(result.requiresCommunityConfirmation && !result.requiresMediaConfirmation)
    #expect(await flow.creates == 1)
    #expect(await flow.headers == 1)
    #expect(await flow.reads == 0)
    #expect(try await f.drafts.drafts(owner: f.owner).drafts.isEmpty)
  }
  @Test func membershipChangedBeforeSendingLeavesNoJournalAndNeverCreates() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try CommunityTestFlow(root: f.root)
    await flow.configure(nonMember: true)
    let coordinator = try f.coordinator(flow)
    _ = try await coordinator.start(f.draft, owner: f.owner)
    #expect(try await final(coordinator, f).phase == .failed(.preparing))
    #expect(await flow.creates == 0)
    #expect(await flow.reads == 0)
    #expect(try await f.drafts.publication(for: f.draft.id, owner: f.owner) == nil)
    #expect(try await f.drafts.drafts(owner: f.owner).drafts == [f.draft])
  }
  @Test func aLostAcknowledgementIsNotReplayedOrCheckedByGuessingAnIdentity() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try CommunityTestFlow(root: f.root)
    // The create reaches X, but its acknowledgement cannot be stored: the outcome is unknown,
    // so both this run and the cold run must report verifying instead of a clean failure.
    await flow.configure(lost: true)
    let first = try f.coordinator(flow)
    _ = try await first.start(f.draft, owner: f.owner)
    #expect(try await final(first, f).phase == .failed(.publishing))
    let cold = try f.coordinator(flow)
    #expect(try await cold.start(f.draft, owner: f.owner).phase == .failed(.publishing))
    #expect(await flow.creates == 1)
    #expect(await flow.reads == 0)
    var edited = f.draft
    edited.target = .newPost
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await f.drafts.save(edited, owner: f.owner)
    }
  }
  /// Guards the acknowledgement rule: a create that X accepted but the store cannot attach to
  /// its claim is superseded, never a clean failure or a success.
  @Test func anUnstorableAcknowledgementIsSuperseded() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try CommunityTestFlow(root: f.root)
    let drafts = f.drafts
    let draft = f.draft
    let owner = f.owner
    await flow.configure(
      afterCreate: {
        // X accepted the post, but the claim disappears before its acknowledgement is stored.
        guard let receipt = try await drafts.publication(for: draft.id, owner: owner) else {
          Issue.record("the claim must exist before the create")
          return
        }
        _ = try await drafts.abandonPublication(draft.id, attempt: receipt.attempt, owner: owner)
      })
    let coordinator = try f.coordinator(flow)
    _ = try await coordinator.start(draft, owner: owner)
    let phase = try await final(coordinator, f).phase
    guard case .failed(let stage) = phase else {
      Issue.record("a lost acknowledgement must fail the run, got \(phase)")
      return
    }
    #expect(stage == .verifying, "the create reached X, so the outcome is verifying, not preparing")
    #expect(await flow.creates == 1)
    #expect(await flow.reads == 0)
  }

  @Test func concurrentEditorsGrantOnlyOneCommunityCreate() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try CommunityTestFlow(root: f.root)
    let first = try f.coordinator(flow)
    let second = try f.coordinator(flow)
    async let a = first.publish(f.draft, owner: f.owner)
    async let b = second.publish(f.draft, owner: f.owner)
    _ = try? await a
    _ = try? await b
    #expect(await flow.creates == 1)
  }
  @Test func staleOwnerAtDurableClaimCannotIssueCreateOrConsumeTheDraft() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try CommunityTestFlow(root: f.root)
    await flow.configure(beforeClaim: {
      await f.drafts.synchronize(AccountRef(id: f.owner.id, sessionGeneration: 2))
    })
    let coordinator = try f.coordinator(flow)
    await #expect(throws: PublishFailure.self) {
      try await coordinator.publish(f.draft, owner: f.owner)
    }
    #expect(await flow.creates == 0)
    #expect(await flow.reads == 0)
  }
}
