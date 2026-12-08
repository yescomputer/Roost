import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostProtocol
import RoostTestSupport
import RoostText
import Testing

@testable import RoostUI

private actor QuoteWrites: PostMutationPerforming {
  private(set) var calls = 0
  func perform(_ action: PostAction, desired: Bool, post: PostIdentity, owner: AccountRef)
    async throws -> MutationOutcome
  {
    calls += 1
    return .applied
  }
}

private struct RefusedQuoteSave: PostInteractionSaving {
  func savePostInteraction(_ confirmation: ConfirmedPostInteraction, owner: AccountRef) async throws
  {
    throw CocoaError(.fileWriteOutOfSpace)
  }
}

struct QuoteInteractionTests {
  private let owner = AccountRef(id: AccountID(userID: "quote-owner"), sessionGeneration: 1)
  private let original = PostIdentity(postID: "quote-original")
  private let quoting = PostIdentity(postID: "quote-container")

  private func page(_ store: TimelineStore, account: AccountRef, timeline: TimelineKind)
    async throws
    -> TimelineBinding
  {
    let query = QueryIdentity(account: account.id, timeline: timeline)
    let binding = try await store.bind(slotID: UUID(), query: query, account: account)
    let ticket = try await store.begin(.refresh, binding: binding)
    var source = PostPatch(id: original)
    source.content = .value(
      .plain(
        TextDocument(
          rawText: "A quiet walk beside the river.", textRevision: "1", indexUnit: .unicodeScalar)))
    source.counts = [.likes: .value(10), .reposts: .value(4), .bookmarks: .value(0)]
    var quote = PostPatch(id: quoting)
    quote.content = .value(
      .plain(
        TextDocument(
          rawText: "This looks like a lovely place.", textRevision: "1", indexUnit: .unicodeScalar))
    )
    quote.quote = .value(.present(original))
    quote.counts = [.likes: .value(2)]
    var entities = EntityDelta()
    entities.posts = [source, quote]
    entities.postViewers = [original, quoting].map {
      PostViewerPatch(
        account: account.id, post: $0,
        fields: [.liked: .value(false), .reposted: .value(false), .bookmarked: .value(false)],
        visibility: .value(.visible))
    }
    try await store.commit(
      NormalizedBatch(
        entities: entities,
        patch: TimelinePatch(
          query: query, direction: .refresh,
          instructions: [
            .add([
              TimelineEntry(
                id: EntryIdentity(query: query, entryID: "quotation"), sortIndex: "1",
                content: .item(.post(.present(quoting), repost: nil)))
            ])
          ]), issues: []), ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
    return binding
  }

  private func lease(_ ticket: TimelineLoadTicket) -> RequestLease {
    RequestLease(
      credential: CredentialRef(
        account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: ticket.generation)
  }

  private func serverUpdate(
    _ store: TimelineStore, binding: TimelineBinding,
    action: PostAction, value: Bool?, count: Int?,
    ticket pending: TimelineLoadTicket? = nil
  ) async throws {
    let ticket: TimelineLoadTicket
    if let pending {
      ticket = pending
    } else {
      ticket = try await store.begin(.refresh, binding: binding)
    }
    var post = PostPatch(id: original)
    post.counts[action.count] = count.map(FieldInput.value) ?? .null
    var delta = EntityDelta()
    delta.posts = [post]
    delta.postViewers = [
      PostViewerPatch(
        account: binding.account.id, post: original,
        fields: [action.field: value.map(FieldInput.value) ?? .null])
    ]
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(query: binding.query, direction: .refresh, instructions: []),
        issues: []), ticket: ticket, lease: lease(ticket))
  }

  private func projectedQuote(_ store: TimelineStore, binding: TimelineBinding) async throws -> (
    PostRowModel, QuoteRowModel
  ) {
    let rows = try await TimelineProjector().project(store.snapshot(binding))
    let row = try #require(rows.first?.children.first)
    guard case .post(let parent) = row.content else { throw CocoaError(.coderInvalidValue) }
    return (parent, try #require(parent.quote))
  }

  @Test func anAvailableQuoteWithoutTextKeepsItsMediaAndAuthorAvatar() async throws {
    let store = TimelineStore()
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    let author = UserIdentity(userID: "quote-author")
    var source = PostPatch(id: original)
    source.author = .value(author)
    source.media = .value([
      Media(
        id: .remote("quoted-photo"), kind: .image,
        previewURL: URL(string: "https://pbs.twimg.com/media/quoted.jpg"), alt: "A river",
        width: 1200, height: 800, durationMilliseconds: nil, variants: [])
    ])
    var quote = PostPatch(id: quoting)
    quote.content = .value(
      .plain(TextDocument(rawText: "Look at this.", textRevision: "1", indexUnit: .unicodeScalar)))
    quote.quote = .value(.present(original))
    var user = UserPatch(id: author, fetchedAt: Date())
    user.name = .value("River walker")
    user.avatarURL = .value(try #require(URL(string: "https://pbs.twimg.com/profile_images/a.jpg")))
    var entities = EntityDelta()
    entities.posts = [source, quote]
    entities.users = [user]
    entities.postViewers = [original, quoting].map {
      PostViewerPatch(account: owner.id, post: $0, fields: [:], visibility: .value(.visible))
    }
    try await store.commit(
      NormalizedBatch(
        entities: entities,
        patch: TimelinePatch(
          query: query, direction: .refresh,
          instructions: [
            .add([
              TimelineEntry(
                id: EntryIdentity(query: query, entryID: "media-quotation"), sortIndex: "1",
                content: .item(.post(.present(quoting), repost: nil)))
            ])
          ]), issues: []), ticket: ticket, lease: lease(ticket))
    let (_, projected) = try await projectedQuote(store, binding: binding)
    #expect(projected.available && projected.text == nil)
    #expect(projected.media.map(\.id) == [.remote("quoted-photo")])
    #expect(projected.authorAvatar?.lastPathComponent == "a.jpg")
    #expect(TimelinePostView.quoteBody(available: true, text: nil) == .none)
    #expect(TimelinePostView.quoteBody(available: true, text: AttributedString("")) == .none)
    #expect(
      TimelinePostView.quoteBody(available: false, text: AttributedString("x")) == .unavailable)
    #expect(TimelinePostView.quoteBody(available: true, text: AttributedString("x")) == .text)
  }

  @Test func linkCoversThatCroppingWouldCutAreShownWhole() {
    #expect(PostCardView.coverFills(aspect: 1.91, width: 360))
    #expect(!PostCardView.coverFills(aspect: 1, width: 360))
    #expect(!PostCardView.coverFills(aspect: 0.75, width: 360))
    #expect(!PostCardView.coverFills(aspect: 4, width: 360))
  }

  @Test(.timeLimit(.minutes(1)), arguments: PostAction.allCases)
  func bothDirectionsReachQuotesAndOldReadsWithoutChangingTheQuotingPost(action: PostAction)
    async throws
  {
    let store = TimelineStore()
    let home = try await page(store, account: owner, timeline: .home)
    let detail = try await page(store, account: owner, timeline: .post)
    let other = AccountRef(id: AccountID(userID: "quote-other"), sessionGeneration: 1)
    let foreign = try await page(store, account: other, timeline: .home)
    let old = try await store.archive(home)
    let pending = try await store.begin(.refresh, binding: home)
    let writes = QuoteWrites()
    let coordinator = PostInteractionCoordinator(store: store, performer: writes)
    var events = await coordinator.events().makeAsyncIterator()
    let target = PostInteractionTarget(owner: owner, post: original, action: action)
    let initial = try #require(
      old.posts.first { $0.post.id == original }?.post.counts[action.count])
    for desired in [true, false] {
      await coordinator.submit(desired, target: target, confirmed: !desired)
      let event = try #require(await events.next())
      #expect(event.value == desired && event.target == target)
      if desired {
        try await serverUpdate(
          store, binding: home, action: action, value: false, count: initial, ticket: pending)
      }
      for binding in [home, detail] {
        let (parent, quote) = try await projectedQuote(store, binding: binding)
        #expect(quote.id == original && quote.viewer[action.field] == desired)
        #expect(quote.counts[action.count] == initial + (desired ? 1 : 0))
        #expect(
          parent.id == quoting && parent.viewer[.liked] == false && parent.counts[.likes] == 2)
        #expect(quote.interactionPost(owner: owner).id == original)
      }
      #expect(try await projectedQuote(store, binding: foreign).1.viewer[action.field] == false)
    }
    let reopened = try await store.bind(slotID: UUID(), query: home.query, account: owner)
    try await store.replay(old, ticket: store.beginReplay(reopened))
    #expect(try await projectedQuote(store, binding: reopened).1.viewer[action.field] == false)
    #expect(await writes.calls == 2)
  }

  @Test(.timeLimit(.minutes(1)))
  func unknownCountsStayUnknownAndAReadBetweenActionsProvidesTheNewBaseline() async throws {
    let store = TimelineStore()
    let home = try await page(store, account: owner, timeline: .home)
    let writes = QuoteWrites()
    let coordinator = PostInteractionCoordinator(store: store, performer: writes)
    var events = await coordinator.events().makeAsyncIterator()
    let target = PostInteractionTarget(owner: owner, post: original, action: .like)
    await coordinator.submit(true, target: target, confirmed: false)
    _ = try #require(await events.next())
    while case .pending = await coordinator.state(for: target) { await Task.yield() }
    try await serverUpdate(store, binding: home, action: .like, value: false, count: 23)
    await coordinator.submit(true, target: target, confirmed: false)
    _ = try #require(await events.next())
    #expect(try await projectedQuote(store, binding: home).1.counts[.likes] == 24)
    while case .pending = await coordinator.state(for: target) { await Task.yield() }
    try await serverUpdate(store, binding: home, action: .like, value: nil, count: nil)
    await coordinator.submit(true, target: target, confirmed: false)
    _ = try #require(await events.next())
    let quote = try await projectedQuote(store, binding: home).1
    #expect(quote.viewer[.liked] == true && quote.counts[.likes] == nil)
    #expect(await writes.calls == 3)
  }

  @Test(arguments: [PostAction.like, .repost])
  func newerReadsBeatDelayedConfirmationAndStaleWritesButAColdStoreCanReadAgain(action: PostAction)
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let store = TimelineStore()
    let home = try await page(store, account: owner, timeline: .home)
    let quote = try await page(store, account: owner, timeline: .search)
    let old = try await store.archive(home)
    for binding in [home, quote] {
      try await cache.write(
        store.archive(binding), ticket: cache.prepareWrite(query: binding.query, owner: owner))
    }
    let pending = try await cache.prepareWrite(query: home.query, owner: owner)
    let (receipt, removal) = try await store.confirmPostInteraction(
      action, value: action != .repost, outcome: .applied, post: original, account: owner)
    let confirmation = try #require(receipt)
    try await serverUpdate(
      store, binding: home, action: action, value: action == .repost, count: 88)
    try await cache.write(
      store.archive(home), ticket: cache.prepareWrite(query: home.query, owner: owner))
    if let removal { _ = try await cache.saveRepostRemoval(removal, owner: owner) }
    try await cache.savePostInteraction(confirmation, owner: owner)
    await #expect(throws: TimelineCacheError.self) { try await cache.write(old, ticket: pending) }
    await cache.close()
    let cold = try TimelineFileCache(root: root)
    try await cold.write(old, ticket: cold.prepareWrite(query: home.query, owner: owner))
    for binding in [home, quote] {
      guard case .hit(let archive, _) = try await cold.read(query: binding.query, owner: owner)
      else {
        Issue.record("Missing saved page")
        continue
      }
      let source = try #require(archive.posts.first { $0.post.id == original })
      #expect(source.viewer.fields[action.field] == (action == .repost))
      #expect(source.post.counts[action.count] == 88)
    }
    let newStore = TimelineStore()
    let fresh = try await page(newStore, account: owner, timeline: .home)
    try await cold.write(
      newStore.archive(fresh), ticket: cold.prepareWrite(query: fresh.query, owner: owner))
    guard case .hit(let saved, _) = try await cold.read(query: fresh.query, owner: owner) else {
      Issue.record("Missing new process read")
      return
    }
    #expect(saved.posts.first { $0.post.id == original }?.post.counts[.likes] == 10)
  }

  @Test func unknownInteractionFactsClearOlderClosedCopies() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let store = TimelineStore()
    let home = try await page(store, account: owner, timeline: .home)
    let closed = try await page(store, account: owner, timeline: .search)
    try await cache.write(
      store.archive(closed),
      ticket: cache.prepareWrite(query: closed.query, owner: owner))
    for action in PostAction.allCases {
      try await serverUpdate(store, binding: home, action: action, value: nil, count: nil)
    }
    let confirmation = try #require(
      await store.confirmPostInteraction(
        .like, value: true, outcome: .applied, post: original, account: owner
      ).0)
    try await cache.savePostInteraction(confirmation, owner: owner)
    await cache.close()
    let cold = try TimelineFileCache(root: root)
    guard case .hit(let archive, _) = try await cold.read(query: closed.query, owner: owner) else {
      Issue.record("Missing closed page")
      return
    }
    let saved = try #require(archive.posts.first { $0.post.id == original })
    #expect(saved.viewer.fields[.liked] == true)
    #expect(saved.viewer.fields[.reposted] == nil && saved.viewer.fields[.bookmarked] == nil)
    #expect(PostAction.allCases.allSatisfy { saved.post.counts[$0.count] == nil })
  }

  @MainActor @Test(.timeLimit(.minutes(1)))
  func failedOfflineSaveIsReportedWithoutResendingTheConfirmedInteraction() async throws {
    let store = TimelineStore()
    let home = try await page(store, account: owner, timeline: .home)
    let writes = QuoteWrites()
    let coordinator = PostInteractionCoordinator(
      store: store, performer: writes, interactionPersistence: RefusedQuoteSave())
    let model = PostInteractionsModel(coordinator: coordinator)
    await model.prepareObservation()
    let target = PostInteractionTarget(owner: owner, post: original, action: .like)
    await coordinator.submit(true, target: target, confirmed: false)
    try await waitForObservation { model.cacheWriteFailed }
    #expect(model.cacheWriteFailed && model.failure == nil)
    #expect(await coordinator.state(for: target) == .idle)
    #expect(await writes.calls == 1)
    #expect(try await projectedQuote(store, binding: home).1.viewer[.liked] == true)
  }

  @Test(.timeLimit(.minutes(1)))
  func confirmationUpdatesClosedQuoteCopiesWithoutChangingTheirParentOrOtherAccount() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let store = TimelineStore()
    let home = try await page(store, account: owner, timeline: .home)
    let closed = try await page(store, account: owner, timeline: .search)
    let other = AccountRef(id: AccountID(userID: "quote-other"), sessionGeneration: 1)
    let foreign = try await page(store, account: other, timeline: .home)
    for binding in [home, closed, foreign] {
      try await cache.write(
        store.archive(binding),
        ticket: cache.prepareWrite(query: binding.query, owner: binding.account))
    }
    _ = try await store.close(closed)
    let writes = QuoteWrites()
    let coordinator = PostInteractionCoordinator(
      store: store, performer: writes, persistence: cache)
    var events = await coordinator.events().makeAsyncIterator()
    await coordinator.submit(
      true, target: PostInteractionTarget(owner: owner, post: original, action: .like),
      confirmed: false)
    let event = try #require(await events.next())
    #expect(event.cacheSaved == true)
    await cache.close()
    let cold = try TimelineFileCache(root: root)
    for binding in [home, closed, foreign] {
      guard
        case .hit(let saved, _) = try await cold.read(query: binding.query, owner: binding.account)
      else {
        Issue.record("Missing cached quotation")
        continue
      }
      let source = try #require(saved.posts.first { $0.post.id == original })
      let expected = binding.account == owner
      #expect(source.viewer.fields[.liked] == expected)
      #expect(source.post.counts[.likes] == (expected ? 11 : 10))
      let parent = try #require(saved.posts.first { $0.post.id == quoting })
      #expect(parent.viewer.fields[.liked] == false && parent.post.counts[.likes] == 2)
    }
    #expect(await writes.calls == 1)
  }
}
