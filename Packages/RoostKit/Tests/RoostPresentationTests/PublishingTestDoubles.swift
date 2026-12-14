import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence

/// A coordinator whose uploader can never send media; `scratch` holds its upload segments.
func offlinePublishCoordinator(
  drafts: DraftStore, attachments: any AttachmentStoring, scratch: URL,
  publisher: any PostCreating, category: String? = nil, threadDrafts: ThreadDraftStore? = nil,
  mediaPolicy: PostMediaPolicy = .ordinary, pollCards: PollCardCapabilities? = nil
) throws -> PublishCoordinator {
  PublishCoordinator(
    drafts: drafts, attachments: attachments,
    uploader: MediaUploader(
      commands: UnavailableUploadCommands(), policy: try ProcessingWaitPolicy(), scratch: scratch),
    publisher: publisher, category: { _, _ in category }, pollCards: pollCards,
    threadDrafts: threadDrafts, mediaPolicy: mediaPolicy)
}

/// Refuses every post it is asked to create.
struct UnavailablePostPublisher: PostCreating {
  var capabilities: PostCreationCapabilities = []
  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    throw PublishingError.unavailable
  }
}

/// Never confirms a thread post.
struct UnavailableThreadVerifier: ThreadPostVerifying {
  var failure: any Error = PublishingError.unavailable
  func detail(_ post: PostIdentity, owner: AccountRef) async throws -> ThreadPostDetail {
    throw failure
  }
}

/// Dispatches each post it accepts, then holds it until `release()`.
actor PausedPostPublisher: PostCreating {
  /// `.polls` accepts standard posts and polls and validates only polls; `.threads` accepts
  /// standard posts and thread items and validates like the default `PostCreating`.
  enum Shape: Sendable { case polls, threads }

  nonisolated let capabilities: PostCreationCapabilities
  private let shape: Shape
  private let postID: String
  private var waiting: CheckedContinuation<Void, Never>?
  private var arrivals: [CheckedContinuation<Void, Never>] = []
  private(set) var calls = 0

  init(_ shape: Shape, postID: String) {
    self.shape = shape
    self.postID = postID
    capabilities = shape == .polls ? [.standard, .poll] : [.standard, .threadItem]
  }

  func validate(_ validation: PostCreationValidation, owner: AccountRef) async throws {
    switch (shape, validation) {
    case (.polls, .poll), (.threads, .intentTargets): return
    case (.threads, .communityMedia): throw CommunityPostingError.unavailable
    default: throw PublishingError.unavailable
    }
  }

  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    switch (shape, request) {
    case (_, .standard), (.polls, .poll), (.threads, .threadItem):
      try await beforeSend()
      calls += 1
      onDispatched()
      await withCheckedContinuation { continuation in
        waiting = continuation
        for arrival in arrivals { arrival.resume() }
        arrivals.removeAll()
      }
      return PostIdentity(postID: postID)
    default:
      throw PublishingError.unavailable
    }
  }

  func entered() async {
    if waiting == nil { await withCheckedContinuation { arrivals.append($0) } }
  }

  func release() {
    waiting?.resume()
    waiting = nil
  }
}

/// A request clock whose time never advances and whose sleeps return at once.
actor ImmediateRequestClock: RequestClock {
  func now() -> Duration { .zero }
  func sleep(for duration: Duration) {}
}

/// An `AttachmentStoring` double that forwards every call it does not implement to `base`.
protocol ForwardingAttachmentStoring: AttachmentStoring {
  var base: AttachmentStore { get }
}

extension ForwardingAttachmentStoring {
  func importFile(from source: URL, owner: AccountID, contentType: String?) throws
    -> DraftAttachment
  {
    try base.importFile(from: source, owner: owner, contentType: contentType)
  }
  func importFile(from source: URL, owner: AccountRef, contentType: String?) throws
    -> DraftAttachment
  {
    try base.importFile(from: source, owner: owner, contentType: contentType)
  }
  func importFile(movingFrom source: URL, owner: AccountRef, contentType: String?) throws
    -> DraftAttachment
  {
    try base.importFile(movingFrom: source, owner: owner, contentType: contentType)
  }
  func url(for attachment: DraftAttachment, owner: AccountID) throws -> URL {
    try base.url(for: attachment, owner: owner)
  }
  func remove(_ attachment: DraftAttachment, owner: AccountID) throws {
    try base.remove(attachment, owner: owner)
  }
  func removeIfPresent(_ attachment: DraftAttachment, owner: AccountID) throws {
    try base.removeIfPresent(attachment, owner: owner)
  }
  func removeAccount(_ owner: AccountID) throws { try base.removeAccount(owner) }
  func synchronize(_ owners: Set<AccountRef>) { base.synchronize(owners) }
  func synchronize(_ owners: Set<AccountRef>, revision: UInt64) {
    base.synchronize(owners, revision: revision)
  }
  func beginRemoval(_ owner: AccountID) { base.beginRemoval(owner) }
  func drainAndRemoveAccount(_ owner: AccountID) async throws {
    try await base.drainAndRemoveAccount(owner)
  }
}

/// A `DraftStoring` double that forwards every call it does not implement to `base`.
protocol ForwardingDraftStoring: DraftStoring {
  var base: DraftStore { get }
}

extension ForwardingDraftStoring {
  func validateOwner(_ owner: AccountRef) async throws {
    try await base.validateOwner(owner)
  }
  func drafts(owner: AccountRef) async throws -> DraftBatch {
    try await base.drafts(owner: owner)
  }
  func draft(_ id: UUID, owner: AccountRef) async throws -> Draft? {
    try await base.draft(id, owner: owner)
  }
  func save(_ draft: Draft, owner: AccountRef) async throws -> Draft {
    try await base.save(draft, owner: owner)
  }
  @discardableResult
  func delete(_ id: UUID, revision: UUID, owner: AccountRef) async throws -> [DraftAttachment] {
    try await base.delete(id, revision: revision, owner: owner)
  }
}

extension ForwardingDraftStoring where Self: DraftBatchDeleting {
  var batchDeletionStoreID: ObjectIdentifier { base.batchDeletionStoreID }
}

/// Post drafts listed from `drafts`, with the threads and unreadable entries of `threads`.
func combinedDraftListing(
  _ drafts: DraftStore, threads: ThreadDraftStore, owner: AccountRef
) async throws -> DraftBatch {
  let postBatch = try await drafts.drafts(owner: owner)
  let threadBatch = try await DraftStore(persistence: threads.persistence).drafts(owner: owner)
  return DraftBatch(
    drafts: postBatch.drafts,
    unreadable: postBatch.unreadable + threadBatch.unreadable,
    threads: threadBatch.threads)
}
