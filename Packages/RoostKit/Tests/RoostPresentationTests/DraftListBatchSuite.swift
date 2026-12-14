import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostPersistence

/// One signed-in account's in-memory draft and thread stores, with attachments under `root`.
struct DraftListFixture {
  let owner: AccountRef
  let database: PersistenceActor
  let drafts: DraftStore
  let threads: ThreadDraftStore
  let attachments: AttachmentStore
  let root: URL
}

/// The fixture of the draft list batch suites.
@MainActor protocol DraftListBatchSuite {
  /// The account `setup()` signs in when no other is named.
  var defaultUserID: String { get }
}

extension DraftListBatchSuite {
  func setup(userID: String? = nil) async throws -> DraftListFixture {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await installOfflineLogin(userID: userID ?? defaultUserID, in: database)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    return DraftListFixture(
      owner: owner, database: database, drafts: DraftStore(persistence: database),
      threads: ThreadDraftStore(persistence: database), attachments: AttachmentStore(root: root),
      root: root)
  }

  /// Coordinators that cannot upload media and never confirm a thread post.
  func coordinators(_ f: DraftListFixture, publisher: any PostCreating) throws
    -> (PublishCoordinator, ThreadPublishCoordinator)
  {
    let publishing = try offlinePublishCoordinator(
      drafts: f.drafts, attachments: f.attachments,
      scratch: f.root.appendingPathComponent("segments"), publisher: publisher,
      threadDrafts: f.threads)
    let threadPublishing = ThreadPublishCoordinator(
      threads: f.threads, drafts: f.drafts, publishing: publishing,
      verifier: UnavailableThreadVerifier(failure: ThreadDetailError.unconfirmed))
    return (publishing, threadPublishing)
  }

  /// A two-part thread; `attachments[i]` belong to part `i + 1`.
  func thread(_ owner: AccountID, prefix: String, attachments: [[DraftAttachment]] = [])
    -> ThreadDraft
  {
    ThreadDraft(
      owner: owner,
      items: [
        Draft(
          owner: owner, target: .newPost, text: "\(prefix) part 1",
          attachments: attachments.first ?? []),
        Draft(
          owner: owner, target: .newPost, text: "\(prefix) part 2",
          attachments: attachments.count > 1 ? attachments[1] : []),
      ])
  }
}
