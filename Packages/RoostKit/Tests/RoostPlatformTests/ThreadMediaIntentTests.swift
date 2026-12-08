import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostApplication
@testable import RoostLive
@testable import RoostPlatform
@testable import RoostSynthetic

struct ThreadMediaIntentTests {
  private let owner = AccountRef(
    id: AccountID(userID: "synthetic-thread-media-owner"), sessionGeneration: 1)

  private func item(count: Int, target: DraftTarget = .newPost, threadID: UUID? = UUID()) -> Draft {
    let media = (0..<count).map { index in
      let video = index == 1
      let description = video ? nil : "Photo \(index) 🐦"
      return DraftAttachment(
        relativePath: "synthetic-\(index)", contentType: video ? "video/mp4" : "image/png",
        byteCount: 1,
        upload: UploadedMedia(
          mediaID: "synthetic-media-\(index)", byteCount: 1,
          sha256: String(repeating: "a", count: 64), uploadedAt: Date(),
          altText: description.map { .confirmed($0) }), altText: description)
    }
    return Draft(
      owner: owner.id, target: target, text: "A short colour note 🐦", attachments: media,
      revision: UUID(), threadID: threadID)
  }

  @Test(arguments: [2, 3, 4])
  func linkedEvidenceDoesNotGrantIndependentPublishing(count: Int) throws {
    let child = item(count: count)
    let media = try #require(ThreadMediaIntent.evidence(child))
    #expect(media.count == count && media[1].kind == .video)
    #expect(MixedMediaIntent.evidence(child) == nil)
    let independent = item(count: count, threadID: nil)
    #expect(ThreadMediaIntent.evidence(independent) == nil)
    #expect(MixedMediaIntent.evidence(independent) == media)
  }

  @Test func evidenceRefusesUnconfirmedDescriptionsMissingUploadsAndOtherTargets() {
    var child = item(count: 3)
    child.attachments[0].upload?.altText = .pending("Photo 0 🐦")
    #expect(ThreadMediaIntent.evidence(child) == nil)
    child = item(count: 3)
    child.attachments[0].upload = nil
    #expect(ThreadMediaIntent.evidence(child) == nil)
    child = item(count: 3)
    child.attachments[0].altText = "Changed description"
    #expect(ThreadMediaIntent.evidence(child) == nil)
    #expect(
      ThreadMediaIntent.evidence(item(count: 3, target: .quote(.init(postID: "other")))) == nil)
    #expect(ThreadMediaIntent.evidence(item(count: 3, target: .reply(.init(postID: "")))) == nil)
  }

  @Test(arguments: ["order", "type", "alt", "author", "body"])
  func sameMediaIDsCannotConfirmChangedIntent(field: String) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let ledger = try SyntheticThreadPosts(root: root)
    let child = item(count: 3)
    let media = try #require(ThreadMediaIntent.evidence(child))
    let post = try await ledger.createPhotoVideo(text: child.text, media: media, owner: owner)
    let detail = try await ledger.detail(post, owner: owner)
    let group = ThreadDraft(id: try #require(child.threadID), owner: owner.id, items: [child])
    let confirmation = try ThreadPublishCoordinator.confirmation(
      detail, item: child, group: group, owner: owner)
    #expect(confirmation.post == post)
    #expect(
      try ThreadMediaParent(confirmation: confirmation, draft: child).matches(detail, owner: owner))
    var changed = child
    var changedOwner = owner
    switch field {
    case "order": changed.attachments.reverse()
    case "type":
      // Keep a valid mixed composition and the same IDs, but exchange photo/video kinds.
      let first = changed.attachments[0]
      let video = changed.attachments[1]
      changed.attachments[0] = DraftAttachment(
        id: first.id, relativePath: first.relativePath, contentType: "video/mp4", byteCount: 1,
        upload: first.upload)
      changed.attachments[1] = DraftAttachment(
        id: video.id, relativePath: video.relativePath, contentType: "image/png", byteCount: 1,
        upload: video.upload)
    case "alt":
      changed.attachments[0].altText = "A different photograph"
      changed.attachments[0].upload?.altText = .confirmed("A different photograph")
    case "author":
      changedOwner = AccountRef(id: AccountID(userID: "synthetic-other"), sessionGeneration: 1)
    default: changed.text = "A different note"
    }
    #expect(throws: ThreadDetailError.unconfirmed) {
      try ThreadPublishCoordinator.confirmation(
        detail, item: changed, group: group, owner: changedOwner)
    }
    #expect(
      try !ThreadMediaParent(confirmation: confirmation, draft: changed)
        .matches(detail, owner: changedOwner))
  }

  @Test func replyConfirmationRequiresTheActualConfirmedPrefix() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let ledger = try SyntheticThreadPosts(root: root)
    let first = item(count: 2)
    let firstPost = try await ledger.createPhotoVideo(
      text: first.text, media: #require(ThreadMediaIntent.evidence(first)), owner: owner)
    let firstDetail = try await ledger.detail(firstPost, owner: owner)
    var group = ThreadDraft(id: try #require(first.threadID), owner: owner.id, items: [first])
    let prefix = try ThreadPublishCoordinator.confirmation(
      firstDetail, item: first, group: group, owner: owner)
    let child = item(count: 3, target: .reply(firstPost), threadID: group.id)
    group = ThreadDraft(id: group.id, owner: owner.id, items: [first, child], confirmed: [prefix])
    let post = try await ledger.createPhotoVideo(
      text: child.text, target: child.target,
      media: #require(ThreadMediaIntent.evidence(child)), owner: owner)
    let detail = try await ledger.detail(post, owner: owner)
    #expect(
      try ThreadPublishCoordinator.confirmation(detail, item: child, group: group, owner: owner)
        .parent == firstPost)
    let wrong = ThreadDraft(id: group.id, owner: owner.id, items: group.items)
    #expect(throws: ThreadDetailError.unconfirmed) {
      try ThreadPublishCoordinator.confirmation(detail, item: child, group: wrong, owner: owner)
    }
  }

  @Test func matchingCommunityPostCannotConfirmAnOrdinaryThreadRoot() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let ledger = try SyntheticThreadPosts(root: root)
    let child = Draft(owner: owner.id, target: .newPost, text: "A community note", threadID: UUID())
    let group = ThreadDraft(id: try #require(child.threadID), owner: owner.id, items: [child])
    let post = try await ledger.createCommunity(
      text: child.text,
      target: CommunityDraftTarget(id: "synthetic-community", name: "Local group", broadcast: true),
      owner: owner)
    let detail = try await ledger.detail(post, owner: owner)
    #expect(
      detail.matches(text: child.text, mediaIDs: []) && detail.author.userID == owner.id.userID)
    #expect(throws: ThreadDetailError.unconfirmed) {
      try ThreadPublishCoordinator.confirmation(detail, item: child, group: group, owner: owner)
    }
  }
}
