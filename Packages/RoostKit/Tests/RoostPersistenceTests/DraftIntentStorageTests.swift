import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import Testing

/// Tagged photos, remote GIFs and source videos as the draft store keeps them: shared files,
/// the stored intent fields, and an uncertain publication's release.
struct DraftIntentStorageTests {
  private let owner = AccountRef(id: AccountID(userID: "900001"), sessionGeneration: 1)

  private func setup() async throws -> (DraftStore, AttachmentStore, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let database = try await PersistenceActor.open(
      url: root.appendingPathComponent("drafts.store"))
    let context = UUID()
    try await database.beginLogin(account: owner.id, contextID: context)
    try await database.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: owner.id, loginContextID: context),
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await database.commitLogin(contextID: context)
    try await database.finishLoginCleanup(contextID: context)
    return (DraftStore(persistence: database), AttachmentStore(root: root), root)
  }

  private func photo(_ attachments: AttachmentStore, _ root: URL) throws -> DraftAttachment {
    let url = root.appendingPathComponent("picked-\(UUID().uuidString).png")
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 3, count: 32).write(to: url)
    return try attachments.importFile(from: url, owner: owner.id, contentType: "image/png")
  }

  private func videoSource() throws -> DraftVideoSource {
    try #require(
      DraftVideoSource(
        post: PostIdentity(postID: "123"), author: UserIdentity(userID: "456"),
        username: "someone"))
  }

  /// F01: a cleanup deletes only files no other row references.
  @Test func deletingADraftKeepsAFileAnotherDraftStillReferences() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let shared = try photo(attachments, root)
    let file = try attachments.url(for: shared, owner: owner.id)
    let keep = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "keep", attachments: [shared]),
      owner: owner)
    let remove = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "remove", attachments: [shared]),
      owner: owner)
    let files = try await drafts.delete(
      remove.id, revision: try #require(remove.revision), owner: owner)
    #expect(files.isEmpty, "the shared file is still referenced")
    #expect(FileManager.default.fileExists(atPath: file.path))
    let after = try await drafts.drafts(owner: owner)
    #expect(after.drafts.map(\.id) == [keep.id])

    // Once the last reference goes, the file is returned for deletion.
    let last = try await drafts.delete(
      keep.id, revision: try #require(keep.revision), owner: owner)
    #expect(last.map(\.id) == [shared.id])
  }

  /// A remote GIF and a source video keep their intent through a save and a cold read.
  @Test func remoteGifAndSourceVideoIntentsSurviveSaveAndColdRead() async throws {
    let (drafts, _, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let address = try #require(
      URL(string: "https://media3.giphy.com/media/v1.synthetic/alpha/giphy.gif"))
    let gif = try #require(
      DraftRemoteGif(
        provider: .giphy, assetID: "alpha", sourceURL: address, previewURL: address,
        thumbnailURL: nil, originalAltText: "Alpha GIF", width: 480, height: 400))
    var remote = Draft(owner: owner.id, target: .newPost, text: "GIF post")
    remote.attachments = [DraftAttachment(remoteGif: gif, altText: "Alpha GIF")]
    let savedRemote = try await drafts.save(remote, owner: owner)
    var video = Draft(owner: owner.id, target: .newPost, text: "Video post")
    video.videoSource = try videoSource()
    let savedVideo = try await drafts.save(video, owner: owner)

    let database = try await PersistenceActor.open(url: root.appendingPathComponent("drafts.store"))
    let reopened = try await DraftStore(persistence: database).drafts(owner: owner)
    let gifDraft = try #require(reopened.drafts.first { $0.id == savedRemote.id })
    #expect(gifDraft.creationIntent == .remoteGif)
    #expect(gifDraft.remoteGif?.remoteGif?.assetID == "alpha")
    let videoDraft = try #require(reopened.drafts.first { $0.id == savedVideo.id })
    #expect(videoDraft.creationIntent == .sourceVideo)
    #expect(videoDraft.videoSource?.post.postID == "123")
    #expect(videoDraft.videoSource?.username == "someone")
  }

  /// F02: an uncertain-publication release keeps every intent field.
  @Test func acknowledgedUncertaintyKeepsTheSource() async throws {
    let (drafts, _, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    var draft = Draft(owner: owner.id, target: .newPost, text: "source")
    draft.videoSource = try videoSource()
    let saved = try await drafts.save(draft, owner: owner)
    let receipt = try await drafts.beginPublication(
      saved, owner: owner, requiresMediaVerification: false)
    let released = try await drafts.acknowledgeUncertainPublication(
      saved.id, attempt: receipt.attempt, owner: owner)
    #expect(released.videoSource?.post.postID == "123")
    let cold = try #require(try await drafts.drafts(owner: owner).drafts.first)
    #expect(released.videoSource == cold.videoSource)
  }
}
