import Foundation
import Observation
import RoostApplication
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostText
import SwiftUI
import Synchronization
import Testing

@testable import RoostDomain
@testable import RoostUI

/// Values the timeline reads on every body pass are computed once and stay equal across passes,
/// without changing what they mean.
@MainActor struct TimelineRenderingStabilityTests {
  private let owner = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)

  private func post(text: String?, username: String? = "author") -> PostRowModel {
    PostRowModel(
      id: PostIdentity(postID: "12345"), owner: owner, revision: 1,
      author: UserRowModel(
        id: UserIdentity(userID: "42"), name: "Author", username: username, avatar: nil,
        bio: nil, followers: nil, following: nil, available: true),
      text: text.map(AttributedString.init), createdAt: nil, counts: [:], media: [],
      quote: nil, repostedBy: nil, article: nil, available: true)
  }

  @Test func rowRevisionAndLinkMatchTheirDirectComputation() {
    var row = post(text: "Hello 中文 👋")
    let revision = RoostDomain.Translation.revision(of: "Hello 中文 👋")
    let link = CanonicalLink.post(PostIdentity(postID: "12345"), username: "author")
    #expect(row.textRevision == revision)
    #expect(row.textRevision == revision)
    #expect(row.canonicalLink == link)
    #expect(row.draggingLink == link)
    // A copy that changes another field keeps the same text, author and link.
    row.viewer = [.liked: true]
    #expect(row.textRevision == revision)
    #expect(row.canonicalLink == link)
    #expect(post(text: nil).textRevision == nil)
    #expect(
      post(text: "x", username: nil).canonicalLink
        == CanonicalLink.post(PostIdentity(postID: "12345"), username: nil))
  }

  @Test func quoteRowRevisionMatchesDirectComputationAndCachesPerRowValue() {
    var quote = QuoteRowModel(
      id: PostIdentity(postID: "67890"), author: "Quoted",
      text: AttributedString("Hello 中文 👋"), available: true)
    let expected = RoostDomain.Translation.revision(of: "Hello 中文 👋")
    var hashCalls = 0
    let hash: (String) -> String = { value in
      hashCalls += 1
      return RoostDomain.Translation.revision(of: value)
    }
    #expect(quote.textRevision(using: hash) == expected)
    #expect(quote.textRevision(using: hash) == expected)
    #expect(quote.textRevision == expected)
    #expect(hashCalls == 1)
    // A copy that changes another field keeps the cached revision without re-hashing.
    quote.viewer = [.liked: true]
    #expect(quote.textRevision(using: hash) == expected)
    #expect(hashCalls == 1)
    // Nil text caches nil without invoking the hash closure.
    let empty = QuoteRowModel(
      id: PostIdentity(postID: "67891"), author: "Quoted", text: nil, available: true)
    #expect(empty.textRevision(using: hash) == nil)
    #expect(empty.textRevision == nil)
    #expect(hashCalls == 1)
  }

  @Test func renderingIdentityComparesAndHashesLikeItsEntries() {
    let home = QueryIdentity(account: owner.id, timeline: .home)
    let list = QueryIdentity(account: owner.id, timeline: .list, owner: "7")
    let a = TimelineRowRenderingIdentity.entry(EntryIdentity(query: home, entryID: "a"))
    let same = TimelineRowRenderingIdentity.entry(EntryIdentity(query: home, entryID: "a"))
    let other = TimelineRowRenderingIdentity.entry(EntryIdentity(query: home, entryID: "b"))
    let otherQuery = TimelineRowRenderingIdentity.entry(EntryIdentity(query: list, entryID: "a"))
    let focal = TimelineRowRenderingIdentity.focal(home, owner)
    #expect(a == same && a.hashValue == same.hashValue)
    #expect(a != other && a != otherQuery && a != focal)
    #expect(focal == .focal(home, owner))
    #expect(focal != .focal(list, owner))
    #expect(focal != .focal(home, AccountRef(id: owner.id, sessionGeneration: 2)))
    #expect(Set([a, same, other, otherQuery, focal]).count == 4)
  }

  nonisolated private static func tree(_ id: String) -> TimelineFeedback {
    TimelineFeedback(
      roots: [id],
      actions: [
        id: .init(
          id: id, type: "SeeFewer", prompt: id, confirmation: id, childKeys: [], hasUndo: true,
          encodedFeedbackRequest: nil, percentEncodedQuery: "")
      ])
  }

  @Test func feedbackIndexFindsWhatAScanOfTheStateFound() {
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "ranked")
    var state = TimelineState(query: query)
    state.generation = 3
    let post = TimelineItemContent.post(.present(.init(postID: "1")), repost: nil)
    func entry(_ id: String, _ content: TimelineEntryContent, _ tree: TimelineFeedback?)
      -> TimelineEntry
    {
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: id), sortIndex: id, content: content,
        feedback: tree)
    }
    state.entries = [
      entry("plain", .item(post), Self.tree("plain")),
      entry("plain", .item(post), Self.tree("duplicate")),
      entry(
        "module",
        .module([
          TimelineModuleItem(id: "c1", content: post, feedback: nil),
          TimelineModuleItem(id: "c1", content: post, feedback: Self.tree("later")),
          TimelineModuleItem(id: "c2", content: post, feedback: Self.tree("c2")),
        ]), Self.tree("module")),
      entry("bare", .item(post), nil),
    ]
    let index = TimelineFeedbackIndex(state)
    func id(_ entryID: String) -> EntryIdentity { EntryIdentity(query: query, entryID: entryID) }
    #expect(index.generation == 3)
    #expect(index.tree(entry: id("plain"), child: nil) == Self.tree("plain"))
    // A child of an entry that is not a module reads the entry's own tree, as before.
    #expect(index.tree(entry: id("plain"), child: "c9") == Self.tree("plain"))
    #expect(index.tree(entry: id("module"), child: nil) == Self.tree("module"))
    #expect(index.tree(entry: id("module"), child: "c1") == nil)
    #expect(index.tree(entry: id("module"), child: "c2") == Self.tree("c2"))
    #expect(index.tree(entry: id("module"), child: "missing") == nil)
    #expect(index.tree(entry: id("bare"), child: nil) == nil)
    #expect(index.tree(entry: id("absent"), child: nil) == nil)
    #expect(TimelineFeedbackIndex().generation == nil)
    #expect(TimelineFeedbackIndex(state) == index)
  }

  private actor FeedbackSource: TimelineFeedbackServing {
    func state(_ position: FeedbackPosition) async -> FeedbackState? {
      FeedbackState(position: position, tree: TimelineRenderingStabilityTests.tree("root"))
    }
    func perform(_ position: FeedbackPosition, key: String?, undo: Bool, retryUnknown: Bool)
      async -> FeedbackState?
    { nil }
  }

  @Test func feedbackForOnePositionDoesNotInvalidateAnother() async {
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "ranked")
    let binding = TimelineBinding(slotID: UUID(), identity: UUID(), query: query, account: owner)
    let first = FeedbackPosition(binding: binding, generation: 1, entryID: "first")
    let second = FeedbackPosition(binding: binding, generation: 1, entryID: "second")
    let model = TimelineFeedbackModel(source: FeedbackSource(), owner: owner)
    #expect(model.state(at: first) == nil && !model.isBusy(first))
    func notifications(during change: () async -> Void) async -> Int {
      let changes = AsyncStream<Void>.makeStream()
      withObservationTracking {
        _ = model.state(at: first)
        _ = model.isBusy(first)
      } onChange: {
        changes.continuation.yield(())
      }
      await change()
      changes.continuation.finish()
      var count = 0
      for await _ in changes.stream { count += 1 }
      return count
    }
    #expect(await notifications { await model.restore(second) } == 0)
    #expect(model.state(at: second) == model.states[second] && model.states[second] != nil)
    #expect(await notifications { await model.restore(first) } == 1)
    #expect(model.state(at: first) == model.states[first] && model.states[first] != nil)
    model.invalidate()
    #expect(model.state(at: first) == nil && model.state(at: second) == nil)
  }

  @Test func pollRefreshAndFocalTranslationCompareByTheirReferences() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    func reader() throws -> TimelineReader {
      TimelineReader(
        store: TimelineStore(),
        cache: try TimelineFileCache(root: root.appendingPathComponent(UUID().uuidString)),
        source: UnconfiguredTimelineDataSource())
    }
    let shared = try reader()
    let action = PollPostRefreshAction(reader: shared, owner: owner)
    #expect(action == PollPostRefreshAction(reader: shared, owner: owner))
    #expect(action != PollPostRefreshAction(reader: try reader(), owner: owner))
    #expect(
      action
        != PollPostRefreshAction(
          reader: shared, owner: AccountRef(id: owner.id, sessionGeneration: 2)))
    let translation = PostTranslationModel()
    let post = PostIdentity(postID: "1")
    let focal = FocalPostTranslation(owner: owner, post: post, model: translation)
    #expect(focal == FocalPostTranslation(owner: owner, post: post, model: translation))
    #expect(focal != FocalPostTranslation(owner: owner, post: post, model: PostTranslationModel()))

    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "ranked")
    let binding = TimelineBinding(slotID: UUID(), identity: UUID(), query: query, account: owner)
    let position = FeedbackPosition(binding: binding, generation: 1, entryID: "first")
    let feedbackModel = TimelineFeedbackModel(source: FeedbackSource(), owner: owner)
    let feedback = PostRecommendationFeedback(
      position: position, tree: Self.tree("root"), model: feedbackModel)
    #expect(
      feedback
        == PostRecommendationFeedback(
          position: position, tree: Self.tree("root"), model: feedbackModel))
    #expect(
      feedback
        != PostRecommendationFeedback(
          position: position, tree: Self.tree("root"),
          model: TimelineFeedbackModel(source: FeedbackSource(), owner: owner)))

    let row = self.post(text: "Hello")
    let menuState = TimelinePostMenuState()
    let menu = TimelinePostMenuContent(
      post: row, expanded: false, previewOnly: false, recommendationFeedback: feedback,
      shownTranslation: nil, copyableFocalTranslation: nil, canTranslate: true,
      translation: translation, menuState: menuState)
    #expect(
      menu
        == TimelinePostMenuContent(
          post: row, expanded: false, previewOnly: false, recommendationFeedback: feedback,
          shownTranslation: nil, copyableFocalTranslation: nil, canTranslate: true,
          translation: translation, menuState: menuState))
    #expect(
      menu
        != TimelinePostMenuContent(
          post: row, expanded: false, previewOnly: false, recommendationFeedback: feedback,
          shownTranslation: nil, copyableFocalTranslation: nil, canTranslate: false,
          translation: translation, menuState: menuState))
    #expect(
      menu
        != TimelinePostMenuContent(
          post: row, expanded: false, previewOnly: false, recommendationFeedback: feedback,
          shownTranslation: nil, copyableFocalTranslation: nil, canTranslate: true,
          translation: translation, menuState: TimelinePostMenuState()))
  }

  @Test func routeOpenersFromTheSameStackAreEqualAndPushOnce() {
    let stack = RouteStack()
    let zoom = ReadingZoomNavigation()
    let opener = RouteOpener(stack: stack, zoom: zoom, tab: .home, account: owner)
    #expect(opener == RouteOpener(stack: stack, zoom: zoom, tab: .home, account: owner))
    #expect(opener != RouteOpener(stack: RouteStack(), zoom: zoom, tab: .home, account: owner))
    #expect(opener != RouteOpener(stack: stack, zoom: zoom, tab: .search, account: owner))
    let route = AppRoute.post(PostIdentity(postID: "1"))
    opener.open(route)
    opener.open(route)
    opener.open(route, zoomSource: nil)
    #expect(stack.path == [route])
    var opened: [AppRoute] = []
    let closure = RouteOpener { opened.append($0) }
    #expect(closure != RouteOpener { opened.append($0) })
    closure.open(route, zoomSource: nil)
    #expect(opened == [route])
  }

  @Test func openingErrorsCarryTheirMessageToShortcuts() {
    #expect(
      AppOpeningError.busy.localizedStringResource.key
        == "Another opening request is waiting. Open Roost to finish it.")
    #expect(
      AppOpeningError.tooLarge.localizedStringResource.key
        == "This text is too long to open in the editor.")
    #expect(
      AppOpeningError.tooLarge.errorDescription
        == String(localized: AppOpeningError.tooLarge.localizedStringResource))
  }

  @Test func estimatedPostAndQuoteWidthsMatchColumnGeometry() {
    #expect(
      TimelinePostView.estimatedContentWidth(
        containerWidth: 393, hasAvatarColumn: true, density: .comfortable) == 305)
    #expect(
      TimelinePostView.estimatedContentWidth(
        containerWidth: 402, hasAvatarColumn: true, density: .comfortable) == 314)
    #expect(
      TimelinePostView.estimatedContentWidth(
        containerWidth: 440, hasAvatarColumn: true, density: .comfortable) == 352)
    #expect(
      TimelinePostView.estimatedContentWidth(
        containerWidth: 440, hasAvatarColumn: true, density: .compact) == 354)
    #expect(
      TimelinePostView.estimatedContentWidth(
        containerWidth: 440, hasAvatarColumn: true, density: .spacious) == 348)
    #expect(
      TimelinePostView.estimatedContentWidth(
        containerWidth: 440, hasAvatarColumn: false, density: .comfortable) == 400)
    #expect(
      TimelinePostView.estimatedContentWidth(
        containerWidth: 1024, hasAvatarColumn: true, density: .comfortable) == 592)
    #expect(
      TimelinePostView.estimatedContentWidth(
        containerWidth: 1024, hasAvatarColumn: false, density: .comfortable) == 640)
    #expect(
      TimelinePostView.estimatedContentWidth(
        containerWidth: nil, hasAvatarColumn: true, density: .comfortable)
        == TimelinePostView.fallbackWidth)
    #expect(
      TimelinePostView.estimatedContentWidth(
        containerWidth: 440, hasAvatarColumn: true, density: .comfortable, previewOnly: true)
        == TimelinePostView.fallbackWidth)

    #expect(
      TimelineQuoteCard.estimatedTextWidth(availableWidth: 352, hasSideThumbnail: false) == 328)
    #expect(
      TimelineQuoteCard.estimatedTextWidth(availableWidth: 352, hasSideThumbnail: true) == 246)
    #expect(
      TimelineQuoteCard.estimatedTextWidth(availableWidth: 305, hasSideThumbnail: false) == 281)
    #expect(
      TimelineQuoteCard.estimatedTextWidth(availableWidth: 305, hasSideThumbnail: true) == 199)
  }

  private actor StubImageLoader: ImageLoading {
    func preview(_ request: ImageRequest) async throws -> LoadedImage? { nil }
    func load(_ request: ImageRequest) async throws -> LoadedImage {
      throw CancellationError()
    }
  }

  @Test func timelineRowViewDoesNotReadReplyOrderControlEnvironmentDirectly() {
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: "12345")
    let reply = TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: "reply-1"),
      pinned: false,
      children: [TimelineChildRow(id: "reply-1", content: .post(post(text: "Reply")))],
      occurrences: [])
    let rowView = TimelineRowView(
      row: reply, version: UUID(), focused: false, query: query, account: owner,
      model: TimelinePageModel(), renderingID: UUID(), images: StubImageLoader(),
      environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
      scope: ReadingZoomScope(owner: owner), zoomNamespace: Namespace().wrappedValue,
      revealedPosts: [], loads: [:], readStartedAt: nil, canReadEarlier: false,
      windowLoading: false, showsWindowGaps: false, sectionControls: nil,
      localSearchControls: nil, reveal: { _ in }, openMedia: { _, _, _, _, _ in })
    let rowReadsAnyViewEnvironment = Mirror(reflecting: rowView).children.contains {
      type(of: $0.value) == Environment<AnyView?>.self
    }
    let leafReadsAnyViewEnvironment = Mirror(reflecting: FocalReplyOrderControl()).children
      .contains {
        type(of: $0.value) == Environment<AnyView?>.self
      }
    #expect(!rowReadsAnyViewEnvironment)
    #expect(leafReadsAnyViewEnvironment)
  }

  @Test func retainedPagesBoundsCapacityByLeastRecentlyUsedAndAlwaysKeepsSelected() {
    let joined = QueryIdentity(account: owner.id, timeline: .communities, owner: owner.id.userID)
    let recent = QueryIdentity(
      account: owner.id, timeline: .communitiesFeed, owner: owner.id.userID, sort: "recent")
    let trending = QueryIdentity(
      account: owner.id, timeline: .communitiesFeed, owner: owner.id.userID, sort: "trending")
    let exploreAll = QueryIdentity(
      account: owner.id, timeline: .communitiesExplore, owner: owner.id.userID, child: nil)
    let exploreSwift = QueryIdentity(
      account: owner.id, timeline: .communitiesExplore, owner: owner.id.userID, child: "swift")
    let exploreDesign = QueryIdentity(
      account: owner.id, timeline: .communitiesExplore, owner: owner.id.userID, child: "design")

    var retained = RetainedPages<QueryIdentity>(limit: 4)
    for query in [joined, recent, trending, exploreAll] {
      retained.visit(query)
    }
    #expect(retained.count == 4)
    #expect(retained.order == [joined, recent, trending, exploreAll])

    // Revisiting joined refreshes its recency without changing count.
    retained.visit(joined)
    #expect(retained.count == 4)
    #expect(retained.order == [recent, trending, exploreAll, joined])

    // Visiting a 5th query evicts the least recently used (recent) and retains joined + new query.
    retained.visit(exploreSwift)
    #expect(retained.count == 4)
    #expect(!retained.contains(recent))
    #expect(retained.contains(joined) && retained.contains(exploreSwift))
    #expect(retained.order == [trending, exploreAll, joined, exploreSwift])

    // Revisiting an evicted query re-adds it and evicts the next oldest (trending).
    retained.visit(recent)
    #expect(retained.count == 4)
    #expect(!retained.contains(trending))
    #expect(retained.order == [exploreAll, joined, exploreSwift, recent])

    // Visiting another topic keeps count bounded and always preserves the current selection.
    retained.visit(exploreDesign)
    #expect(retained.count == 4)
    #expect(retained.order.last == exploreDesign)
    #expect(!retained.contains(exploreAll))

    // Minimum limit is clamped to 1 so the selected page is never evicted.
    var minimal = RetainedPages<QueryIdentity>(limit: 0)
    minimal.visit(joined)
    #expect(minimal.order == [joined])
    minimal.visit(recent)
    #expect(minimal.order == [recent])
  }

  @MainActor private final class CountingLazyModel: LazyStateInitializable {
    static var allocations = 0
    init() { Self.allocations += 1 }
  }

  @Test func lazyStateBoxDefersModelAllocationUntilFirstAccessAndPreservesIdentity() throws {
    CountingLazyModel.allocations = 0
    let boxes = (0..<10).map { _ in LazyStateBox<CountingLazyModel>() }
    #expect(CountingLazyModel.allocations == 0)
    #expect(boxes.allSatisfy { $0.existing == nil })

    let surviving = boxes[0]
    let first = surviving.value
    let second = surviving.value
    #expect(CountingLazyModel.allocations == 1)
    #expect(first === second && surviving.existing === first)

    // OwnedTimelinePageModel likewise stays unallocated until first .model read.
    let owned = OwnedTimelinePageModel()
    #expect(owned.existing == nil)
    let pageModel = owned.model
    #expect(owned.existing === pageModel && owned.model === pageModel)

    // Constructing view values does not eagerly allocate their @State-owned models.
    let loader = StubImageLoader()
    let environment = MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false)
    let imageRequest = ImageRequest(
      resource: try ImageVariantResolver.resolve(URL(string: "https://example.invalid/image")!),
      environment: environment, maximumDimension: 64)
    let remoteImage = RemoteImage(request: imageRequest, loader: loader)
    let postView = TimelinePostView(
      post: post(text: "Hello"), images: loader, environment: environment, openMedia: { _, _ in })
    let quoteCard = TimelineQuoteCard(
      quote: QuoteRowModel(
        id: PostIdentity(postID: "99"), author: "Author", text: AttributedString("Quote"),
        available: true),
      owner: owner, images: loader, environment: environment, availableWidth: 320,
      previewOnly: false, history: false, openQuote: { _ in })
    let mediaTile = InlineMediaTile(
      media: Media(
        id: .remote("m1"), kind: .video, previewURL: nil, alt: nil, width: 100,
        height: 100, durationMilliseconds: 1000, variants: []),
      owner: owner, images: loader, environment: environment, openGallery: {},
      preview: { EmptyView() })

    func lazyBoxCount(in view: Any, matching modelTypeName: String) -> Int {
      var found = 0
      for child in Mirror(reflecting: view).children {
        let typeName = String(describing: type(of: child.value))
        #expect(typeName != modelTypeName)
        #expect(typeName != "State<\(modelTypeName)>")
        if typeName.contains("LazyStateBox<\(modelTypeName)>") {
          found += 1
          if let state = child.value as? State<LazyStateBox<ImagePresentation>> {
            #expect(state.wrappedValue.existing == nil)
          } else if let state = child.value as? State<LazyStateBox<PostTranslationModel>> {
            #expect(state.wrappedValue.existing == nil)
          } else if let state = child.value as? State<LazyStateBox<TimelinePostMenuState>> {
            #expect(state.wrappedValue.existing == nil)
          } else if let state = child.value as? State<LazyStateBox<InlinePlaybackModel>> {
            #expect(state.wrappedValue.existing == nil)
          }
        }
      }
      return found
    }

    #expect(lazyBoxCount(in: remoteImage, matching: "ImagePresentation") == 1)
    #expect(lazyBoxCount(in: postView, matching: "PostTranslationModel") == 1)
    #expect(lazyBoxCount(in: postView, matching: "TimelinePostMenuState") == 1)
    #expect(lazyBoxCount(in: quoteCard, matching: "PostTranslationModel") == 1)
    #expect(lazyBoxCount(in: mediaTile, matching: "InlinePlaybackModel") == 1)
  }

  @Test func projectorCachesFilterDecisionsAndSkipsLoadsOnlySnapshots() async throws {
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    let authorID = UserIdentity(userID: "author-1")
    let postIDs = ["p-visible", "p-warn", "p-hide"].map { PostIdentity(postID: $0) }
    var delta = EntityDelta()
    delta.posts = [
      {
        var patch = PostPatch(id: postIDs[0])
        patch.content = .value(
          .plain(
            TextDocument(rawText: "Calm update", textRevision: "r1", indexUnit: .unicodeScalar)))
        patch.author = .value(authorID)
        patch.counts = [.likes: .value(1)]
        return patch
      }(),
      {
        var patch = PostPatch(id: postIDs[1])
        patch.content = .value(
          .plain(
            TextDocument(rawText: "Contains spoiler", textRevision: "r1", indexUnit: .unicodeScalar)
          ))
        patch.author = .value(authorID)
        return patch
      }(),
      {
        var patch = PostPatch(id: postIDs[2])
        patch.content = .value(
          .plain(
            TextDocument(
              rawText: "Blocked spam term", textRevision: "r1", indexUnit: .unicodeScalar)))
        patch.author = .value(authorID)
        return patch
      }(),
    ]
    delta.postViewers = [
      PostViewerPatch(account: owner.id, post: postIDs[0], fields: [.liked: .value(false)])
    ]
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Reader")
    author.username = .value("reader")
    delta.users = [author]
    let entries = postIDs.enumerated().map { index, id in
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-\(index)"), sortIndex: "\(10 - index)",
        content: .item(.post(.present(id), repost: nil)))
    }
    let lease = RequestLease(
      credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: ticket.generation)
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: query, direction: .refresh, instructions: [.add(entries)], cursors: [:]),
        issues: []),
      ticket: ticket, lease: lease)

    let rulesV1 = try FilterRuleSet.compile([
      FilterRule(
        id: "warn-spoiler", order: 0,
        expression: FilterExpression(kind: .keyword, source: "spoiler"), fields: .text,
        action: .warn),
      FilterRule(
        id: "hide-spam", order: 1,
        expression: FilterExpression(kind: .keyword, source: "spam"), fields: .text,
        action: .hide),
    ]).get()

    let projector = TimelineProjector()
    func measure(
      _ snapshot: TimelineSnapshot, filters: FilterRuleSet
    ) async throws -> (rows: [TimelineEntryRow], counts: [TimelineProjectionWork.Step: Int]) {
      let counts = Mutex<[TimelineProjectionWork.Step: Int]>([:])
      let rows = try await TimelineProjectionWork.$record.withValue(
        { step in counts.withLock { $0[step, default: 0] += 1 } },
        operation: { try await projector.project(snapshot, filters: filters) })
      return (rows, counts.withLock { $0 })
    }

    // 1. First projection evaluates filter rules once per visible post.
    let initial = try await store.snapshot(binding)
    let first = try await measure(initial, filters: rulesV1)
    #expect(first.counts[.projectedEntry] == 3)
    #expect(first.counts[.filterRuleMatch] == 3)
    #expect(first.rows.count == 2)
    if case .post(let warned) = first.rows[1].children.first?.content {
      #expect(
        warned.filtered
          == FilterNotice(rule: "warn-spoiler", source: "local", summary: "spoiler"))
    } else {
      Issue.record("Expected warned post row")
    }

    // 2. A loads-only transition (`begin`) skips full re-projection while reusing identical rows.
    let refreshTicket = try await store.begin(.refresh, binding: binding)
    let loadingSnapshot = try await store.snapshot(binding)
    #expect(loadingSnapshot.contentRevision == initial.contentRevision)
    let loading = try await measure(loadingSnapshot, filters: rulesV1)
    #expect(loading.counts[.projectedEntry, default: 0] == 0)
    #expect(loading.counts[.filterRuleMatch, default: 0] == 0)
    #expect(loading.rows == first.rows)

    // 3. Like/count mutation re-projects rows to reflect the new count without re-running filters.
    _ = try await store.confirmPostInteraction(
      .like, value: true, outcome: .applied, post: postIDs[0], account: owner)
    let likedSnapshot = try await store.snapshot(binding)
    #expect(likedSnapshot.contentRevision != initial.contentRevision)
    let afterLike = try await measure(likedSnapshot, filters: rulesV1)
    #expect(afterLike.counts[.projectedEntry] == 3)
    #expect(afterLike.counts[.filterRuleMatch, default: 0] == 0)
    #expect(afterLike.rows.count == 2)
    if case .post(let likedPost) = afterLike.rows[0].children.first?.content {
      #expect(likedPost.counts[.likes] == 2)
      #expect(likedPost.viewer[.liked] == true)
      #expect(likedPost.filtered == nil)
    } else {
      Issue.record("Expected liked post row")
    }

    // 4. Changing one post's text re-runs filter matching only for the changed post.
    var editedPatch = PostPatch(id: postIDs[0])
    editedPatch.content = .value(
      .plain(
        TextDocument(
          rawText: "Updated with spoiler", textRevision: "r2", indexUnit: .unicodeScalar)))
    var editDelta = EntityDelta()
    editDelta.posts = [editedPatch]
    let refreshLease = RequestLease(
      credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: refreshTicket.generation)
    try await store.commit(
      NormalizedBatch(
        entities: editDelta,
        patch: TimelinePatch(
          query: query, direction: .refresh, instructions: [.add(entries)], cursors: [:]),
        issues: []),
      ticket: refreshTicket, lease: refreshLease)
    let editedSnapshot = try await store.snapshot(binding)
    let afterEdit = try await measure(editedSnapshot, filters: rulesV1)
    #expect(afterEdit.counts[.filterRuleMatch] == 1)
    if case .post(let editedPost) = afterEdit.rows[0].children.first?.content {
      #expect(
        editedPost.filtered
          == FilterNotice(rule: "warn-spoiler", source: "local", summary: "spoiler"))
    } else {
      Issue.record("Expected warned edited post row")
    }

    // 5. Compiling a new FilterRuleSet invalidates cached decisions and re-evaluates every post.
    let rulesV2 = try FilterRuleSet.compile([
      FilterRule(
        id: "hide-spoiler", order: 0,
        expression: FilterExpression(kind: .keyword, source: "spoiler"), fields: .text,
        action: .hide)
    ]).get()
    #expect(rulesV2.revision != rulesV1.revision)
    let afterRules = try await measure(editedSnapshot, filters: rulesV2)
    #expect(afterRules.counts[.filterRuleMatch] == 3)
    #expect(afterRules.rows.count == 1)
    if case .post(let surviving) = afterRules.rows[0].children.first?.content {
      #expect(surviving.id == postIDs[2])
      #expect(surviving.filtered == nil)
    } else {
      Issue.record("Expected surviving post row")
    }
  }
}
