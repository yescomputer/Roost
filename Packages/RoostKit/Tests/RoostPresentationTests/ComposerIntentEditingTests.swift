import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import Testing

@testable import RoostUI

@Suite(.timeLimit(.minutes(1))) @MainActor struct ComposerIntentEditingTests {
  private let owner = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)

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
    try Data(repeating: 7, count: 64).write(to: url)
    return try attachments.importFile(from: url, owner: owner.id, contentType: "image/png")
  }

  private func gif(_ asset: String = "alpha") throws -> DraftRemoteGif {
    let address = try #require(
      URL(string: "https://media3.giphy.com/media/v1.synthetic/\(asset)/giphy.gif"))
    let value = DraftRemoteGif(
      provider: .giphy, assetID: asset, sourceURL: address, previewURL: address,
      thumbnailURL: nil, originalAltText: "Alpha GIF", width: 480, height: 400)
    return try #require(value)
  }

  private func model(_ drafts: DraftStore, _ attachments: AttachmentStore) -> ComposerModel {
    ComposerModel(owner: owner, drafts: drafts, attachments: attachments)
  }

  @Test func aPersonXRefusesCannotBeTaggedEvenByADirectCall() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let composer = model(drafts, attachments)
    composer.attachments = [try photo(attachments, root)]
    let id = try #require(composer.attachments.first?.id)
    let eligible = try #require(
      TypeaheadUser(
        id: UserIdentity(userID: "1"), name: "Yes", username: "yes", mediaTagging: true))
    let refused = try #require(
      TypeaheadUser(
        id: UserIdentity(userID: "2"), name: "No", username: "no", mediaTagging: false))
    let unknown = try #require(
      TypeaheadUser(
        id: UserIdentity(userID: "3"), name: "Maybe", username: "maybe", mediaTagging: nil))
    composer.addTag(refused, to: id)
    composer.addTag(unknown, to: id)
    #expect(composer.tags(for: id).isEmpty)
    composer.addTag(eligible, to: id)
    composer.addTag(eligible, to: id)
    #expect(composer.tags(for: id).map(\.user.userID) == ["1"])
    composer.removeTag(UserIdentity(userID: "1"), from: id)
    #expect(composer.tags(for: id).isEmpty)
  }

  @Test func tagsStayBoundToTheirOwnPhotoWhenAttachmentsMove() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let composer = model(drafts, attachments)
    let first = try photo(attachments, root)
    let second = try photo(attachments, root)
    composer.attachments = [first, second]
    let person = try #require(
      TypeaheadUser(
        id: UserIdentity(userID: "1"), name: "Yes", username: "yes", mediaTagging: true))
    composer.addTag(person, to: first.id)
    composer.moveAttachment(first.id, by: 1)
    #expect(composer.attachments.map(\.id) == [second.id, first.id])
    #expect(composer.tags(for: first.id).count == 1)
    #expect(composer.tags(for: second.id).isEmpty)
    composer.removeAttachment(first.id)
    #expect(composer.tags(for: second.id).isEmpty)
  }

  @Test func aRemoteGifReplacesPhotosAndKeepsItsOwnAltText() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let composer = model(drafts, attachments)
    composer.attachments = [try photo(attachments, root)]
    #expect(composer.attachRemoteGif(try gif()))
    #expect(composer.attachments.count == 1 && composer.attachments[0].isRemote)
    #expect(composer.creationIntent == .remoteGif)
    #expect(composer.gifAltText == "Alpha GIF")
    composer.setGifAltText("Changed")
    #expect(composer.gifAltText == "Changed")
    composer.addTag(
      try #require(
        TypeaheadUser(
          id: UserIdentity(userID: "1"), name: "Yes", username: "yes", mediaTagging: true)),
      to: try #require(composer.attachments.first?.id))
    #expect(composer.tags(for: try #require(composer.attachments.first?.id)).isEmpty)
    composer.removeRemoteGif()
    #expect(composer.attachments.isEmpty)
    #expect(composer.creationIntent == .plain)
  }

  @Test func aSourceVideoCountsItsLinkInThePostLengthAndCanBeRemoved() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let composer = model(drafts, attachments)
    let source = try #require(
      DraftVideoSource(
        post: PostIdentity(postID: "123"), author: UserIdentity(userID: "456"),
        username: "someone"))
    composer.text = String(repeating: "a", count: 279)
    #expect(composer.remaining >= 0, "the comment alone fits")
    #expect(composer.attachVideoSource(source))
    #expect(composer.creationIntent == .sourceVideo)
    #expect(composer.remaining < 0, "the appended source link counts")
    #expect(!composer.canPost)
    composer.removeVideoSource()
    #expect(composer.videoSource == nil)
    #expect(composer.remaining >= 0)
  }

  @Test func twoIntentsAreRefusedTogether() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let composer = model(drafts, attachments)
    let source = try #require(
      DraftVideoSource(
        post: PostIdentity(postID: "123"), author: UserIdentity(userID: "456"),
        username: "someone"))
    #expect(composer.attachVideoSource(source))
    #expect(!composer.attachRemoteGif(try gif()))
    #expect(!composer.hasUnsupportedMediaIntents)
  }

  /// A draft keeps tags, the remote GIF and the source video through a save and a cold read.
  @Test func theNewIntentsSurviveSaveAndColdRead() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let composer = model(drafts, attachments)
    composer.attachments = [try photo(attachments, root)]
    let person = try #require(
      TypeaheadUser(
        id: UserIdentity(userID: "1"), name: "Yes", username: "yes", mediaTagging: true))
    let id = try #require(composer.attachments.first?.id)
    composer.addTag(person, to: id)
    composer.text = "Tagged photo"
    #expect(await composer.save())
    let taggedID = try #require(composer.draft.revision != nil ? composer.draft.id : nil)
    let database = try await PersistenceActor.open(url: root.appendingPathComponent("drafts.store"))
    let reopened = try await DraftStore(persistence: database).drafts(owner: owner)
    #expect(reopened.drafts.count == 1)
    let saved = try #require(reopened.drafts.first { $0.id == taggedID })
    #expect(saved.creationIntent == .taggedPhotos)
    #expect(saved.attachments.first?.tags.map(\.user.userID) == ["1"])

    var remote = Draft(owner: owner.id, target: .newPost, text: "GIF post")
    remote.attachments = [
      DraftAttachment(remoteGif: try gif(), altText: "Alpha GIF")
    ]
    let savedRemote = try await DraftStore(persistence: database).save(remote, owner: owner)
    let reread = try await DraftStore(persistence: database).drafts(owner: owner)
    let gifDraft = try #require(reread.drafts.first { $0.id == savedRemote.id })
    #expect(gifDraft.creationIntent == .remoteGif)
    #expect(gifDraft.remoteGif?.remoteGif?.assetID == "alpha")

    var video = Draft(owner: owner.id, target: .newPost, text: "Video post")
    video.videoSource = DraftVideoSource(
      post: PostIdentity(postID: "123"), author: UserIdentity(userID: "456"),
      username: "someone")
    let savedVideo = try await DraftStore(persistence: database).save(video, owner: owner)
    let third = try await DraftStore(persistence: database).drafts(owner: owner)
    let videoDraft = try #require(third.drafts.first { $0.id == savedVideo.id })
    #expect(videoDraft.creationIntent == .sourceVideo)
    #expect(videoDraft.videoSource?.post.postID == "123")
    #expect(videoDraft.videoSource?.username == "someone")
  }

  // MARK: - F08: a failed query never leaves the previous query's rows

  @Test func aFailedSuggestionQueryClearsThePreviousRows() async throws {
    let source = FailingTypeahead()
    let model = SearchSuggestionModel(clock: ImmediateModelClock())
    await source.setFail(false)
    model.update(text: "alpha", account: owner, source: source)
    try await settle { !model.people.isEmpty }
    #expect(model.people.count == 1)
    await source.setFail(true)
    model.update(text: "beta", account: owner, source: source)
    try await settle { model.failed }
    #expect(model.people.isEmpty && model.topics.isEmpty)

    let picker = PhotoTagModel(source: source, owner: owner, clock: ImmediateModelClock())
    await source.setFail(false)
    picker.update("alpha")
    try await settle { !picker.people.isEmpty }
    await source.setFail(true)
    picker.update("beta")
    try await settle { picker.failed }
    #expect(picker.people.isEmpty)
    #expect(picker.failed)
  }

  // MARK: - F09: GIF paging ends on an empty page or a repeated cursor

  @Test func aNewGifQueryShowsLoadingDuringDebounceAndEndsWithAnExplicitEmptyResult() async throws {
    let source = PagingGifs(pages: [GifPage(items: [], nextCursor: nil)])
    let model = GifSearchModel(source: source, owner: owner, clock: ImmediateModelClock())
    model.search("nothing here")
    #expect(model.loading && model.items.isEmpty && !model.failed)
    try await settle { !model.loading }
    #expect(!model.loading && model.items.isEmpty && model.reachedEnd)
    model.stop()
  }

  @Test func gifPagingStopsOnAnEmptyPageOrARepeatedCursor() async throws {
    let page = GifPage(
      items: [
        try #require(
          GifCandidate(
            assetID: "alpha", provider: .giphy, altText: "Alpha",
            previewURL: try #require(
              URL(string: "https://media3.giphy.com/media/v1.synthetic/alpha/giphy.gif")),
            thumbnailURL: nil, width: 1, height: 1))
      ],
      nextCursor: "opaque-1")
    let empty = GifPage(items: [], nextCursor: "opaque-1")
    let source = PagingGifs(pages: [page, empty, empty])
    let model = GifSearchModel(source: source, owner: owner, clock: ImmediateModelClock())
    model.search("coffee")
    try await settle { model.items.count == 1 }
    #expect(model.nextCursor == "opaque-1")
    await model.loadMore()
    #expect(model.nextCursor == nil, "an empty page ends paging")
    #expect(!model.canLoadMore)
    #expect(model.items.count == 1, "the page already on screen stays")

    // A cursor identical to the one just used would loop forever.
    let repeated = PagingGifs(pages: [page, page])
    let second = GifSearchModel(source: repeated, owner: owner, clock: ImmediateModelClock())
    second.search("coffee")
    try await settle { second.items.count == 1 }
    await second.loadMore()
    #expect(second.nextCursor == nil)
    #expect(!second.canLoadMore)
  }

  @Test func aGifCategoryNeverPagesEvenWithACursor() async throws {
    let page = GifPage(
      items: [
        try #require(
          GifCandidate(
            assetID: "alpha", provider: .giphy, altText: "Alpha",
            previewURL: try #require(
              URL(string: "https://media3.giphy.com/media/v1.synthetic/alpha/giphy.gif")),
            thumbnailURL: nil, width: 1, height: 1))
      ],
      nextCursor: "opaque-1")
    let source = PagingGifs(pages: [page, page, page])
    let model = GifSearchModel(source: source, owner: owner, clock: ImmediateModelClock())
    await model.loadCategory()
    #expect(model.items.count == 1)
    #expect(model.nextCursor == nil && !model.canLoadMore)
    #expect(await source.categoryCalls == 1)
  }
  /// F02: an uncertain-publication release keeps every intent field.
  @Test func acknowledgedUncertaintyKeepsTheSource() async throws {
    let (drafts, _, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    var draft = Draft(owner: owner.id, target: .newPost, text: "source")
    draft.videoSource = DraftVideoSource(
      post: PostIdentity(postID: "123"), author: UserIdentity(userID: "456"),
      username: "someone")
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

private actor ImmediateModelClock: RequestClock {
  func now() -> Duration { .zero }
  func sleep(for duration: Duration) {}
}

@MainActor private func settle(_ condition: () -> Bool) async throws {
  for _ in 0..<200 {
    if condition() { return }
    try await Task.sleep(for: .milliseconds(5))
  }
}

private actor FailingTypeahead: TypeaheadSearching {
  private var fails = false
  func setFail(_ value: Bool) { fails = value }
  func typeahead(context: TypeaheadContext, text: String, owner: AccountRef) async throws
    -> TypeaheadResults
  {
    if fails { throw PublishingError.unavailable }
    let user = try #require(
      TypeaheadUser(
        id: UserIdentity(userID: "1"), name: "Alpha", username: "alpha",
        mediaTagging: true))
    let topic = TypeaheadTopic(topic: "#alpha")
    return TypeaheadResults(
      context: context, query: text, users: [user], topics: topic.map { [$0] } ?? [])
  }
}

private actor PagingGifs: GifSearching {
  private var pages: [GifPage]
  private(set) var categoryCalls = 0
  init(pages: [GifPage]) { self.pages = pages }
  func category(_ category: GifCategory, owner: AccountRef) async throws -> GifPage {
    categoryCalls += 1
    return pages.first ?? GifPage(items: [], nextCursor: nil)
  }
  func search(_ query: String, cursor: String?, owner: AccountRef) async throws -> GifPage {
    pages.count > 1 ? pages.removeFirst() : (pages.first ?? GifPage(items: [], nextCursor: nil))
  }

}
