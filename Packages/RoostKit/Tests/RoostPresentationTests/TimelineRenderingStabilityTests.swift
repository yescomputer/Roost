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

    // 3. Like/count mutation re-projects only the affected entry without re-running filters.
    _ = try await store.confirmPostInteraction(
      .like, value: true, outcome: .applied, post: postIDs[0], account: owner)
    let likedSnapshot = try await store.snapshot(binding)
    #expect(likedSnapshot.contentRevision != initial.contentRevision)
    #expect(
      likedSnapshot.postInteractionDelta
        == TimelinePostInteractionDelta(
          previousContentRevision: initial.contentRevision, post: postIDs[0]))
    let afterLike = try await measure(likedSnapshot, filters: rulesV1)
    #expect(afterLike.counts[.projectedEntry] == 1)
    #expect(afterLike.counts[.indexedEntry, default: 0] == 1)
    #expect(afterLike.counts[.filterRuleMatch, default: 0] == 0)
    #expect(afterLike.rows.count == 2)
    #expect(afterLike.rows[1] == first.rows[1])
    #expect(
      afterLike.rows == (try await TimelineProjector().project(likedSnapshot, filters: rulesV1)))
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

  private actor PresentationGate {
    private let starts = AsyncStream<UUID>.makeStream(bufferingPolicy: .bufferingNewest(10))
    private var suspended = false
    private var pending: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var calls = 0

    func started() -> AsyncStream<UUID> { starts.stream }
    func callCount() -> Int { calls }
    func pause() { suspended = true }
    func pass() { suspended = false }
    func resume(_ id: UUID) { pending.removeValue(forKey: id)?.resume() }
    func prepare(_ input: TimelinePresentationInput) async throws -> TimelinePresentation {
      calls += 1
      let value = try await TimelinePresentation.prepare(input)
      if suspended {
        let id = UUID()
        await withCheckedContinuation {
          pending[id] = $0
          starts.continuation.yield(id)
        }
      }
      return value
    }
  }

  private actor SyntheticRowProjector: TimelineProjecting {
    private var calls = 0

    func callCount() -> Int { calls }

    func project(_ snapshot: TimelineSnapshot, filters: FilterRuleSet) async throws
      -> [TimelineEntryRow]
    {
      calls += 1
      let pass = calls
      let query = snapshot.binding.query
      return [
        TimelineEntryRow(
          id: EntryIdentity(query: query, entryID: "synthetic"), pinned: false,
          children: [TimelineChildRow(id: "synthetic", content: .label("pass-\(pass)"))],
          occurrences: [])
      ]
    }
  }

  private func waitFor(_ model: TimelinePageModel, predicate: @MainActor () -> Bool) async throws {
    while !predicate() {
      try Task.checkCancellation()
      let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
      withObservationTracking {
        _ = model.rows
        _ = model.localSearchRows
        _ = model.state
        _ = model.phase
        _ = model.acceptedFilterRevision
        _ = model.feedbackIndex
      } onChange: {
        pair.continuation.yield(())
        pair.continuation.finish()
      }
      for await _ in pair.stream { break }
    }
  }

  private func commitPosts(
    _ items: [(entryID: String, postID: String, text: String, feedback: TimelineFeedback?)],
    query: QueryIdentity, account: AccountRef, binding: TimelineBinding, store: TimelineStore,
    clearing: Bool = false
  ) async throws {
    let ticket = try await store.begin(.refresh, binding: binding)
    let authorID = UserIdentity(userID: "author-1")
    var delta = EntityDelta()
    delta.posts = items.map { item in
      var patch = PostPatch(id: PostIdentity(postID: item.postID))
      patch.author = .value(authorID)
      patch.content = .value(
        .plain(
          TextDocument(rawText: item.text, textRevision: item.text, indexUnit: .unicodeScalar)))
      patch.counts = [.likes: .value(1)]
      return patch
    }
    delta.postViewers = items.map { item in
      PostViewerPatch(
        account: account.id, post: PostIdentity(postID: item.postID),
        fields: [.liked: .value(false)])
    }
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Reader")
    author.username = .value("reader")
    delta.users = [author]
    let entries = items.enumerated().map { index, item in
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: item.entryID),
        sortIndex: "\(items.count - index)",
        content: .item(.post(.present(PostIdentity(postID: item.postID)), repost: nil)),
        feedback: item.feedback)
    }
    let lease = RequestLease(
      credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: ticket.generation)
    let instructions: [TimelineInstruction] = (clearing ? [.clear] : []) + [.add(entries)]
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: query, direction: .refresh, instructions: instructions, cursors: [:]),
        issues: []),
      ticket: ticket, lease: lease)
  }

  @Test(.timeLimit(.minutes(1)))
  func loadsOnlyStateTransitionsReusePresentationAndUpdateGenerationFeedbackAndViewport()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let reader = TimelineReader(
      store: store, cache: try TimelineFileCache(root: root),
      source: UnconfiguredTimelineDataSource())
    let prepareCalls = Mutex(0)
    let model = TimelinePageModel(
      projector: TimelineProjector(),
      prepare: { input in
        prepareCalls.withLock { $0 += 1 }
        return try await TimelinePresentation.prepare(input)
      })
    defer { model.stop() }
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "ranked")
    model.start(query: query, account: owner, reader: reader, refresh: false)
    try await waitFor(model) { model.phase == .ready && model.binding != nil && model.state != nil }
    let binding = try #require(model.binding)

    try await commitPosts(
      [
        (entryID: "e-0", postID: "p-0", text: "First post", feedback: Self.tree("root")),
        (entryID: "e-1", postID: "p-1", text: "Second post", feedback: nil),
      ],
      query: query, account: owner, binding: binding, store: store)
    try await waitFor(model) { model.rows.count == 2 && model.state?.loads[.refresh] == .idle }

    let entry0 = EntryIdentity(query: query, entryID: "e-0")
    let baselineCalls = prepareCalls.withLock { $0 }
    let baselineRowsRevision = model.rowsRevision
    let initialGeneration = try #require(model.state?.generation)
    let initialFeedback = try #require(model.feedbackContext(entry: entry0, child: nil))
    #expect(initialFeedback.0.generation == initialGeneration)
    #expect(initialFeedback.1 == Self.tree("root"))

    let anchor = ViewportAnchor(entryID: "e-1", offset: 42)
    try await store.setViewport(anchor, binding: binding, observation: 1)

    let rowsMutated = Mutex(false)
    withObservationTracking {
      _ = model.rows
    } onChange: {
      rowsMutated.withLock { $0 = true }
    }

    for cycle in 1...3 {
      let ticket = try await store.begin(.refresh, binding: binding)
      try await waitFor(model) { model.state?.loads[.refresh] == .loading(ticket.requestID) }
      let expectedGeneration = initialGeneration + UInt64(cycle)
      #expect(model.state?.generation == expectedGeneration)
      #expect(model.state?.viewport == anchor && model.state?.effect == ViewportEffect.none)
      let loadingFeedback = try #require(model.feedbackContext(entry: entry0, child: nil))
      #expect(loadingFeedback.0.generation == expectedGeneration)
      #expect(loadingFeedback.1 == Self.tree("root"))

      let feedbackMutatedOnCancel = Mutex(false)
      withObservationTracking {
        _ = model.feedbackContext(entry: entry0, child: nil)
      } onChange: {
        feedbackMutatedOnCancel.withLock { $0 = true }
      }
      await store.fail(ticket, reason: .cancelled)
      try await waitFor(model) { model.state?.loads[.refresh] == .idle }
      #expect(model.state?.generation == expectedGeneration)
      #expect(!feedbackMutatedOnCancel.withLock { $0 })
    }

    let failedTicket = try await store.begin(.refresh, binding: binding)
    try await waitFor(model) { model.state?.loads[.refresh] == .loading(failedTicket.requestID) }
    await store.fail(failedTicket, reason: .transport)
    try await waitFor(model) { model.state?.loads[.refresh] == .failed(.transport) }
    #expect(model.state?.generation == initialGeneration + 4)
    #expect(model.feedbackContext(entry: entry0, child: nil)?.0.generation == initialGeneration + 4)

    #expect(prepareCalls.withLock { $0 } == baselineCalls)
    #expect(model.rowsRevision == baselineRowsRevision)
    #expect(!rowsMutated.withLock { $0 })

    // A like updates just the affected row. It must not run another full preparation.
    _ = try await store.confirmPostInteraction(
      .like, value: true, outcome: .applied, post: PostIdentity(postID: "p-0"), account: owner)
    try await waitFor(model) {
      guard case .post(let first) = model.rows.first?.children.first?.content else { return false }
      return first.viewer[.liked] == true && first.counts[.likes] == 2
    }
    #expect(prepareCalls.withLock { $0 } == baselineCalls)
    #expect(model.rowsRevision == baselineRowsRevision + 1)
    #expect(rowsMutated.withLock { $0 })

    // Committing a different entity refreshes rows and feedback trees while begin(.refresh) stays on
    // the fast path.
    let beforeCommitCalls = prepareCalls.withLock { $0 }
    try await commitPosts(
      [(entryID: "e-new", postID: "p-new", text: "Fresh post", feedback: Self.tree("fresh"))],
      query: query, account: owner, binding: binding, store: store, clearing: true)
    try await waitFor(model) { model.rows.map(\.id.entryID) == ["e-new"] }
    #expect(prepareCalls.withLock { $0 } == beforeCommitCalls + 1)
    #expect(
      model.feedbackContext(entry: EntryIdentity(query: query, entryID: "e-new"), child: nil)?.1
        == Self.tree("fresh"))

    // Account switch resets the installed presentation and never leaks old rows or feedback.
    let otherAccount = AccountRef(id: AccountID(userID: "other-reader"), sessionGeneration: 1)
    let otherQuery = QueryIdentity(account: otherAccount.id, timeline: .home, sort: "ranked")
    let beforeSwitchCalls = prepareCalls.withLock { $0 }
    model.start(query: otherQuery, account: otherAccount, reader: reader, refresh: false)
    try await waitFor(model) { model.phase == .ready && model.state?.query == otherQuery }
    #expect(prepareCalls.withLock { $0 } > beforeSwitchCalls)
    #expect(model.rows.isEmpty)
    #expect(
      model.feedbackContext(entry: EntryIdentity(query: query, entryID: "e-new"), child: nil) == nil
    )
  }

  @Test(.timeLimit(.minutes(1)))
  func interleavedInputsDuringLoadsOnlyTransitionsDoNotSkipPreparationOrLeakStaleRows()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    // 1. In-flight local search interleaved with begin(.refresh) must not drop the search result.
    let searchStore = TimelineStore()
    let searchReader = TimelineReader(
      store: searchStore,
      cache: try TimelineFileCache(root: root.appendingPathComponent("search")),
      source: UnconfiguredTimelineDataSource())
    let searchGate = PresentationGate()
    var searchStarts = await searchGate.started().makeAsyncIterator()
    let searchModel = TimelinePageModel(
      projector: TimelineProjector(),
      prepare: { input in try await searchGate.prepare(input) })
    defer { searchModel.stop() }
    let bookmarks = QueryIdentity(account: owner.id, timeline: .bookmarks)
    searchModel.start(query: bookmarks, account: owner, reader: searchReader, refresh: false)
    try await waitFor(searchModel) { searchModel.phase == .ready && searchModel.binding != nil }
    let searchBinding = try #require(searchModel.binding)
    try await commitPosts(
      [
        (entryID: "e-0", postID: "p-0", text: "Alpha apple", feedback: nil),
        (entryID: "e-1", postID: "p-1", text: "Beta banana", feedback: nil),
      ],
      query: bookmarks, account: owner, binding: searchBinding, store: searchStore)
    try await waitFor(searchModel) {
      searchModel.rows.count == 2 && searchModel.state?.loads[.refresh] == .idle
    }

    await searchGate.pause()
    let searchTask = try #require(searchModel.searchLoadedPosts("Alpha"))
    let searchPrepID = try #require(await searchStarts.next())
    let searchRefreshTicket = try await searchStore.begin(.refresh, binding: searchBinding)
    let searchLoadingPrepID = try #require(await searchStarts.next())
    await searchGate.pass()
    await searchGate.resume(searchPrepID)
    await searchTask.value
    await searchGate.resume(searchLoadingPrepID)
    try await waitFor(searchModel) {
      searchModel.state?.loads[.refresh] == .loading(searchRefreshTicket.requestID)
        && searchModel.rows.count == 1
    }
    #expect(searchModel.rows.map(\.id.entryID) == ["e-0"])
    #expect(searchModel.localSearchText == "Alpha")

    let callsAfterSearchInterleave = await searchGate.callCount()
    await searchStore.fail(searchRefreshTicket, reason: .cancelled)
    try await waitFor(searchModel) { searchModel.state?.loads[.refresh] == .idle }
    #expect(await searchGate.callCount() == callsAfterSearchInterleave)
    #expect(searchModel.rows.map(\.id.entryID) == ["e-0"])

    // 2. In-flight filter reprojection interleaved with begin(.refresh) must not leak hidden rows.
    let filterStore = TimelineStore()
    let filterReader = TimelineReader(
      store: filterStore,
      cache: try TimelineFileCache(root: root.appendingPathComponent("filter")),
      source: UnconfiguredTimelineDataSource())
    let filterGate = PresentationGate()
    var filterStarts = await filterGate.started().makeAsyncIterator()
    let filterModel = TimelinePageModel(
      projector: TimelineProjector(),
      prepare: { input in try await filterGate.prepare(input) })
    defer { filterModel.stop() }
    let home = QueryIdentity(account: owner.id, timeline: .home)
    filterModel.start(query: home, account: owner, reader: filterReader, refresh: false)
    try await waitFor(filterModel) { filterModel.phase == .ready && filterModel.binding != nil }
    let filterBinding = try #require(filterModel.binding)
    try await commitPosts(
      [
        (entryID: "e-0", postID: "p-0", text: "Calm update", feedback: nil),
        (entryID: "e-1", postID: "p-1", text: "Hidden secret", feedback: nil),
      ],
      query: home, account: owner, binding: filterBinding, store: filterStore)
    try await waitFor(filterModel) {
      filterModel.rows.count == 2 && filterModel.acceptedFilterRevision == 0
        && filterModel.state?.loads[.refresh] == .idle
    }

    let hideSecret = try FilterRuleSet.compile([
      FilterRule(
        id: "hide-secret", order: 0,
        expression: FilterExpression(kind: .keyword, source: "secret"), fields: .text,
        action: .hide)
    ]).get()
    await filterGate.pause()
    let filterTask = try #require(
      filterModel.reproject(
        TimelineFilters(account: owner.id, revision: 1, rules: hideSecret, settled: true)))
    let filterPrepID = try #require(await filterStarts.next())
    let filterRefreshTicket = try await filterStore.begin(.refresh, binding: filterBinding)
    let filterLoadingPrepID = try #require(await filterStarts.next())
    await filterGate.pass()
    await filterGate.resume(filterLoadingPrepID)
    await filterGate.resume(filterPrepID)
    await filterTask.value
    try await waitFor(filterModel) {
      filterModel.acceptedFilterRevision == 1
        && filterModel.state?.loads[.refresh] == .loading(filterRefreshTicket.requestID)
    }
    #expect(filterModel.rows.map(\.id.entryID) == ["e-0"])

    let callsAfterFilterInterleave = await filterGate.callCount()
    await filterStore.fail(filterRefreshTicket, reason: .cancelled)
    try await waitFor(filterModel) { filterModel.state?.loads[.refresh] == .idle }
    #expect(await filterGate.callCount() == callsAfterFilterInterleave)
    #expect(filterModel.rows.map(\.id.entryID) == ["e-0"])

    // 3. Stale sequences, mismatched filter revisions, and stopped models never use the fast path.
    let currentSnapshot = try await filterStore.snapshot(filterBinding)
    let activeToken = filterModel.renderingID
    let acceptedSequence = filterModel.acceptedSequence
    #expect(
      !filterModel.acceptReusablePresentationIfPossible(
        currentSnapshot, token: activeToken, sequence: acceptedSequence, filterRevision: 1))
    #expect(
      !filterModel.acceptReusablePresentationIfPossible(
        currentSnapshot, token: activeToken, sequence: acceptedSequence + 1, filterRevision: 0))
    filterModel.stop()
    #expect(
      !filterModel.acceptReusablePresentationIfPossible(
        currentSnapshot, token: activeToken, sequence: acceptedSequence + 2, filterRevision: 1))
    #expect(filterModel.rows.isEmpty && filterModel.state == nil)
  }

  @Test(.timeLimit(.minutes(1)))
  func customProjectorAndZeroContentRevisionDoNotSkipPreparation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    // 1. Custom TimelineProjecting implementations must always run project and prepare.
    let customStore = TimelineStore()
    let customReader = TimelineReader(
      store: customStore,
      cache: try TimelineFileCache(root: root.appendingPathComponent("custom")),
      source: UnconfiguredTimelineDataSource())
    let customProjector = SyntheticRowProjector()
    let customPrepareCalls = Mutex(0)
    let customModel = TimelinePageModel(
      projector: customProjector,
      prepare: { input in
        customPrepareCalls.withLock { $0 += 1 }
        return try await TimelinePresentation.prepare(input)
      })
    defer { customModel.stop() }
    let home = QueryIdentity(account: owner.id, timeline: .home)
    customModel.start(query: home, account: owner, reader: customReader, refresh: false)
    try await waitFor(customModel) {
      customModel.phase == .ready && customModel.binding != nil && !customModel.rows.isEmpty
    }
    let customBinding = try #require(customModel.binding)
    let initialProjectCalls = await customProjector.callCount()
    let initialPrepareCalls = customPrepareCalls.withLock { $0 }
    #expect(
      customModel.rows.first?.children.first?.content == .label("pass-\(initialProjectCalls)"))

    let customTicket = try await customStore.begin(.refresh, binding: customBinding)
    try await waitFor(customModel) {
      customModel.state?.loads[.refresh] == .loading(customTicket.requestID)
    }
    #expect(await customProjector.callCount() == initialProjectCalls + 1)
    #expect(customPrepareCalls.withLock { $0 } == initialPrepareCalls + 1)
    #expect(
      customModel.rows.first?.children.first?.content
        == .label("pass-\(initialProjectCalls + 1)"))

    // 2. Snapshots with contentRevision == 0 never skip preparePresentation.
    let zeroStore = TimelineStore()
    let zeroReader = TimelineReader(
      store: zeroStore,
      cache: try TimelineFileCache(root: root.appendingPathComponent("zero")),
      source: UnconfiguredTimelineDataSource())
    let zeroPrepareCalls = Mutex(0)
    let zeroModel = TimelinePageModel(
      projector: TimelineProjector(),
      prepare: { input in
        zeroPrepareCalls.withLock { $0 += 1 }
        return try await TimelinePresentation.prepare(input)
      })
    defer { zeroModel.stop() }
    zeroModel.start(query: home, account: owner, reader: zeroReader, refresh: false)
    try await waitFor(zeroModel) { zeroModel.phase == .ready && zeroModel.binding != nil }
    let zeroBinding = try #require(zeroModel.binding)
    try await commitPosts(
      [(entryID: "e-0", postID: "p-0", text: "Tracked post", feedback: nil)],
      query: home, account: owner, binding: zeroBinding, store: zeroStore)
    try await waitFor(zeroModel) { zeroModel.rows.count == 1 }

    let snapshot = try await zeroStore.snapshot(zeroBinding)
    var zeroState = snapshot.state
    zeroState.generation += 1
    zeroState.loads[.refresh] = .loading(UUID())
    let zeroSnapshot = TimelineSnapshot(
      binding: snapshot.binding, state: zeroState, posts: snapshot.posts, users: snapshot.users,
      relationships: snapshot.relationships, removedReposts: snapshot.removedReposts,
      deletedPosts: snapshot.deletedPosts, deletedLists: snapshot.deletedLists, contentRevision: 0)
    let beforeZeroCalls = zeroPrepareCalls.withLock { $0 }
    let nextSequence = zeroModel.projectionSequence + 1
    #expect(
      !zeroModel.acceptReusablePresentationIfPossible(
        zeroSnapshot, token: zeroModel.renderingID, sequence: nextSequence,
        filterRevision: zeroModel.filterRevision))
    try await zeroModel.prepareAndAccept(
      zeroSnapshot, rows: zeroModel.rawRows, token: zeroModel.renderingID, sequence: nextSequence,
      filterRevision: zeroModel.filterRevision)
    #expect(zeroPrepareCalls.withLock { $0 } == beforeZeroCalls + 1)
    #expect(zeroModel.state?.generation == zeroState.generation)
    #expect(zeroModel.state?.loads[.refresh] == zeroState.loads[.refresh])
  }

  private func measureProjection(
    _ projector: TimelineProjector,
    snapshot: TimelineSnapshot,
    filters: FilterRuleSet = .empty
  ) async throws -> (rows: [TimelineEntryRow], counts: [TimelineProjectionWork.Step: Int]) {
    let counts = Mutex<[TimelineProjectionWork.Step: Int]>([:])
    let rows = try await TimelineProjectionWork.$record.withValue(
      { step in counts.withLock { $0[step, default: 0] += 1 } },
      operation: { try await projector.project(snapshot, filters: filters) })
    return (rows, counts.withLock { $0 })
  }

  @Test func incrementalLikeAndBookmarkReprojectOnlyAffectedEntryAndReuseStoreCache() async throws {
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "ranked")
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    let authorID = UserIdentity(userID: "author-300")
    var delta = EntityDelta()
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Reader")
    author.username = .value("reader")
    delta.users = [author]
    var entries: [TimelineEntry] = []
    entries.reserveCapacity(300)
    delta.posts.reserveCapacity(300)
    delta.postViewers.reserveCapacity(300)
    for index in 0..<300 {
      let id = PostIdentity(postID: "post-\(index)")
      var patch = PostPatch(id: id)
      patch.author = .value(authorID)
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: "Timeline post \(index)", textRevision: "r-\(index)",
            indexUnit: .unicodeScalar)))
      patch.counts = [.likes: .value(10 + index), .bookmarks: .value(2)]
      delta.posts.append(patch)
      delta.postViewers.append(
        PostViewerPatch(
          account: owner.id, post: id,
          fields: [.liked: .value(false), .bookmarked: .value(false)]))
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "e-\(index)"),
          sortIndex: String(9999 - index),
          content: .item(.post(.present(id), repost: nil))))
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

    var stream = try await store.snapshots(binding).makeAsyncIterator()
    let initial = try #require(await stream.next())
    let buildsAfterObserve = await store.snapshotProjectionBuildCount
    #expect(await store.cachedProjectionCount == 1)

    let projector = TimelineProjector()
    let first = try await measureProjection(projector, snapshot: initial)
    #expect(first.counts[.projectedEntry] == 300)
    #expect(first.counts[.indexedEntry] == 300)
    #expect(first.rows.count == 300)

    let likeTarget = PostIdentity(postID: "post-150")
    var totalProjectedEntries = 0
    var totalIndexedEntries = 0
    var latestSnapshot = initial
    var latestRows = first.rows

    for step in 0..<10 {
      let liked = step.isMultiple(of: 2)
      _ = try await store.confirmPostInteraction(
        .like, value: liked, outcome: .applied, post: likeTarget, account: owner)
      let snap = try #require(await stream.next())
      #expect(snap.contentRevision != latestSnapshot.contentRevision)
      #expect(
        snap.postInteractionDelta
          == TimelinePostInteractionDelta(
            previousContentRevision: latestSnapshot.contentRevision, post: likeTarget))
      let result = try await measureProjection(projector, snapshot: snap)
      totalProjectedEntries += result.counts[.projectedEntry, default: 0]
      totalIndexedEntries += result.counts[.indexedEntry, default: 0]
      #expect(result.counts[.projectedEntry] == 1)
      #expect(result.counts[.indexedEntry] == 1)
      if case .post(let updated) = result.rows[150].children.first?.content {
        #expect(updated.viewer[.liked] == liked)
        #expect(updated.counts[.likes] == (liked ? 161 : 160))
      } else {
        Issue.record("Expected updated post at index 150")
      }
      latestSnapshot = snap
      latestRows = result.rows
    }

    let bookmarkTarget = PostIdentity(postID: "post-42")
    for bookmarked in [true, false] {
      _ = try await store.confirmPostInteraction(
        .bookmark, value: bookmarked, outcome: .applied, post: bookmarkTarget, account: owner)
      let snap = try #require(await stream.next())
      let result = try await measureProjection(projector, snapshot: snap)
      totalProjectedEntries += result.counts[.projectedEntry, default: 0]
      totalIndexedEntries += result.counts[.indexedEntry, default: 0]
      #expect(result.counts[.projectedEntry] == 1)
      #expect(result.counts[.indexedEntry] == 1)
      if case .post(let updated) = result.rows[42].children.first?.content {
        #expect(updated.viewer[.bookmarked] == bookmarked)
        #expect(updated.counts[.bookmarks] == (bookmarked ? 3 : 2))
      } else {
        Issue.record("Expected updated bookmarked post at index 42")
      }
      latestSnapshot = snap
      latestRows = result.rows
    }

    #expect(totalProjectedEntries == 12)
    #expect(totalIndexedEntries == 12)
    #expect(await store.snapshotProjectionBuildCount == buildsAfterObserve)
    #expect(latestRows == (try await TimelineProjector().project(latestSnapshot)))

    // A no-op repeat interaction leaves contentRevision unchanged and emits no new revision.
    _ = try await store.confirmPostInteraction(
      .bookmark, value: false, outcome: .alreadySatisfied, post: bookmarkTarget, account: owner)
    let afterNoOp = try await store.snapshot(binding)
    #expect(afterNoOp.contentRevision == latestSnapshot.contentRevision)
    let noOpProjected = try await measureProjection(projector, snapshot: afterNoOp)
    #expect(noOpProjected.counts[.projectedEntry, default: 0] == 0)
    #expect(noOpProjected.rows == latestRows)
  }

  @Test func incrementalInteractionUpdatesAllMixedOccurrencesAndMatchesFullProjection() async throws
  {
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)

    let authorID = UserIdentity(userID: "author-mix")
    let reposterID = UserIdentity(userID: "reposter-mix")
    let targetID = PostIdentity(postID: "target")
    let other1ID = PostIdentity(postID: "other-1")
    let other2ID = PostIdentity(postID: "other-2")
    let repostWrapperID = PostIdentity(postID: "repost-wrapper")
    let quoterID = PostIdentity(postID: "quoter")
    let repostQuoterID = PostIdentity(postID: "repost-quoter")
    let hiddenID = PostIdentity(postID: "hidden-post")

    func makePost(
      _ id: PostIdentity, author: UserIdentity = authorID, text: String, likes: Int = 5,
      quote: PostIdentity? = nil, repost: PostIdentity? = nil
    ) -> PostPatch {
      var patch = PostPatch(id: id)
      patch.author = .value(author)
      patch.content = .value(
        .plain(TextDocument(rawText: text, textRevision: text, indexUnit: .unicodeScalar)))
      patch.counts = [.likes: .value(likes)]
      if let quote { patch.quote = .value(.present(quote)) }
      if let repost { patch.repost = .value(.present(repost)) }
      return patch
    }

    var delta = EntityDelta()
    delta.posts = [
      makePost(targetID, text: "Target body", likes: 10),
      makePost(other1ID, text: "Unrelated one", likes: 1),
      makePost(other2ID, text: "Unrelated two", likes: 2),
      makePost(
        repostWrapperID, author: reposterID, text: "RT wrapper", likes: 0, repost: targetID),
      makePost(quoterID, text: "Quoting target", likes: 3, quote: targetID),
      makePost(
        repostQuoterID, author: reposterID, text: "RT quoter", likes: 0, repost: quoterID),
      makePost(hiddenID, text: "Secret hidden term", likes: 4),
    ]
    delta.postViewers = [
      targetID, other1ID, other2ID, repostWrapperID, quoterID, repostQuoterID, hiddenID,
    ].map {
      PostViewerPatch(account: owner.id, post: $0, fields: [.liked: .value(false)])
    }
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Author")
    author.username = .value("author")
    var reposter = UserPatch(id: reposterID, fetchedAt: Date())
    reposter.name = .value("Reposter")
    reposter.username = .value("reposter")
    delta.users = [author, reposter]

    let entries: [TimelineEntry] = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-ignored"), sortIndex: "100",
        content: .item(.unknown(rawType: "TimelineMessagePrompt", link: nil))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-standalone"), sortIndex: "90",
        content: .item(.post(.present(targetID), repost: nil))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-unrelated"), sortIndex: "80",
        content: .item(.post(.present(other1ID), repost: nil))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-repost"), sortIndex: "70",
        content: .item(
          .post(
            .present(repostWrapperID),
            repost: RepostContext(
              outerPost: repostWrapperID, actor: reposterID, original: .present(targetID))))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-quote"), sortIndex: "60",
        content: .item(.post(.present(quoterID), repost: nil))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-repost-quote"), sortIndex: "50",
        content: .item(
          .post(
            .present(repostQuoterID),
            repost: RepostContext(
              outerPost: repostQuoterID, actor: reposterID, original: .present(quoterID))))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-module"), sortIndex: "40",
        content: .module([
          TimelineModuleItem(id: "m-other", content: .post(.present(other2ID), repost: nil)),
          TimelineModuleItem(id: "m-target", content: .post(.present(targetID), repost: nil)),
        ])),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "e-hidden"), sortIndex: "30",
        content: .item(.post(.present(hiddenID), repost: nil))),
    ]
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

    let rules = try FilterRuleSet.compile([
      FilterRule(
        id: "hide-secret", order: 0,
        expression: FilterExpression(kind: .keyword, source: "hidden"), fields: .text,
        action: .hide)
    ]).get()

    let projector = TimelineProjector()
    let initial = try await store.snapshot(binding)
    let first = try await measureProjection(projector, snapshot: initial, filters: rules)
    #expect(first.counts[.projectedEntry] == 8)
    #expect(
      first.rows.map(\.id.entryID) == [
        "e-standalone", "e-unrelated", "e-repost", "e-quote", "e-repost-quote", "e-module",
      ])

    // 1. Liking `target` rebuilds standalone, repost, quote, repost-of-quote, and module (5 rows).
    _ = try await store.confirmPostInteraction(
      .like, value: true, outcome: .applied, post: targetID, account: owner)
    let afterTargetLike = try await store.snapshot(binding)
    let targetResult = try await measureProjection(
      projector, snapshot: afterTargetLike, filters: rules)
    #expect(targetResult.counts[.projectedEntry] == 5)
    #expect(targetResult.counts[.indexedEntry] == 5)
    #expect(targetResult.counts[.filterRuleMatch, default: 0] == 0)
    #expect(
      targetResult.rows
        == (try await TimelineProjector().project(afterTargetLike, filters: rules)))
    #expect(targetResult.rows[1] == first.rows[1])
    if case .post(let standalone) = targetResult.rows[0].children.first?.content,
      case .post(let reposted) = targetResult.rows[2].children.first?.content,
      case .post(let quoting) = targetResult.rows[3].children.first?.content,
      case .post(let repostQuoting) = targetResult.rows[4].children.first?.content,
      case .post(let moduleOther) = targetResult.rows[5].children.first?.content,
      case .post(let moduleTarget) = targetResult.rows[5].children.last?.content
    {
      #expect(standalone.viewer[.liked] == true && standalone.counts[.likes] == 11)
      #expect(reposted.viewer[.liked] == true && reposted.counts[.likes] == 11)
      #expect(quoting.quote?.viewer[.liked] == true && quoting.quote?.counts[.likes] == 11)
      #expect(
        repostQuoting.quote?.viewer[.liked] == true && repostQuoting.quote?.counts[.likes] == 11)
      #expect(moduleOther.viewer[.liked] == false && moduleOther.counts[.likes] == 2)
      #expect(moduleTarget.viewer[.liked] == true && moduleTarget.counts[.likes] == 11)
    } else {
      Issue.record("Expected mixed post rows")
    }

    // 2. Liking a filter-hidden post rebuilds 0 visible entries and matches full projection.
    _ = try await store.confirmPostInteraction(
      .like, value: true, outcome: .applied, post: hiddenID, account: owner)
    let afterHiddenLike = try await store.snapshot(binding)
    let hiddenResult = try await measureProjection(
      projector, snapshot: afterHiddenLike, filters: rules)
    #expect(hiddenResult.counts[.projectedEntry, default: 0] == 0)
    #expect(hiddenResult.counts[.indexedEntry, default: 0] == 0)
    #expect(
      hiddenResult.rows
        == (try await TimelineProjector().project(afterHiddenLike, filters: rules)))

    // 3. Liking the outer repost wrapper rebuilds only the repost entry (via restrictions.chain).
    _ = try await store.confirmPostInteraction(
      .like, value: true, outcome: .applied, post: repostWrapperID, account: owner)
    let afterWrapperLike = try await store.snapshot(binding)
    let wrapperResult = try await measureProjection(
      projector, snapshot: afterWrapperLike, filters: rules)
    #expect(wrapperResult.counts[.projectedEntry] == 1)
    #expect(wrapperResult.counts[.indexedEntry] == 1)
    #expect(
      wrapperResult.rows
        == (try await TimelineProjector().project(afterWrapperLike, filters: rules)))
  }

  @Test
  func incrementalInteractionFallsBackToFullProjectionOnSkippedRevisionsAccountSwitchAndMutations()
    async throws
  {
    let store = TimelineStore()
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let slotID = UUID()
    let binding = try await store.bind(slotID: slotID, query: query, account: owner)
    try await commitPosts(
      [
        (entryID: "e-0", postID: "p-0", text: "First post", feedback: nil),
        (entryID: "e-1", postID: "p-1", text: "Second post", feedback: nil),
        (entryID: "e-2", postID: "p-2", text: "Third post", feedback: nil),
      ],
      query: query, account: owner, binding: binding, store: store)

    let projector = TimelineProjector()
    var stream = try await store.snapshots(binding).makeAsyncIterator()
    let base = try #require(await stream.next())
    let initial = try await measureProjection(projector, snapshot: base)
    #expect(initial.counts[.projectedEntry] == 3)

    // 1. Frame skipping: two likes coalesce in AsyncStream(.bufferingNewest(1)), so
    // previousContentRevision mismatches and projection falls back to full.
    _ = try await store.confirmPostInteraction(
      .like, value: true, outcome: .applied, post: PostIdentity(postID: "p-0"), account: owner)
    _ = try await store.confirmPostInteraction(
      .like, value: true, outcome: .applied, post: PostIdentity(postID: "p-1"), account: owner)
    let skipped = try #require(await stream.next())
    #expect(skipped.postInteractionDelta?.previousContentRevision != base.contentRevision)
    let afterSkip = try await measureProjection(projector, snapshot: skipped)
    #expect(afterSkip.counts[.projectedEntry] == 3)
    #expect(afterSkip.rows == (try await TimelineProjector().project(skipped)))
    if case .post(let firstPost) = afterSkip.rows[0].children.first?.content,
      case .post(let secondPost) = afterSkip.rows[1].children.first?.content
    {
      #expect(firstPost.viewer[.liked] == true && firstPost.counts[.likes] == 2)
      #expect(secondPost.viewer[.liked] == true && secondPost.counts[.likes] == 2)
    } else {
      Issue.record("Expected updated posts after skipped revision fallback")
    }

    // 2. Non-narrow mutations clear postInteractionDelta and fall back to full projection.
    _ = try await store.confirmPostInteraction(
      .repost, value: false, outcome: .applied, post: PostIdentity(postID: "p-0"), account: owner)
    let afterRepost = try await store.snapshot(binding)
    #expect(afterRepost.postInteractionDelta == nil)
    let repostProjected = try await measureProjection(projector, snapshot: afterRepost)
    #expect(repostProjected.counts[.projectedEntry] == 3)
    #expect(repostProjected.rows == (try await TimelineProjector().project(afterRepost)))

    try await store.applyPostDeletion(PostIdentity(postID: "p-2"), account: owner)
    let afterDelete = try await store.snapshot(binding)
    #expect(afterDelete.postInteractionDelta == nil)
    let deleteProjected = try await measureProjection(projector, snapshot: afterDelete)
    #expect(deleteProjected.counts[.projectedEntry] == 3)
    #expect(deleteProjected.rows == (try await TimelineProjector().project(afterDelete)))

    _ = try await store.applyRelationship(
      .muted, value: true, user: UserIdentity(userID: "author-1"), account: owner)
    let afterMute = try await store.snapshot(binding)
    #expect(afterMute.postInteractionDelta == nil)
    let muteProjected = try await measureProjection(projector, snapshot: afterMute)
    #expect(muteProjected.counts[.projectedEntry] == 3)
    #expect(muteProjected.rows == (try await TimelineProjector().project(afterMute)))

    // Unmute so entries are visible again, then verify filter-change fallback during a like.
    _ = try await store.applyRelationship(
      .muted, value: false, user: UserIdentity(userID: "author-1"), account: owner)
    let unmuted = try await store.snapshot(binding)
    _ = try await measureProjection(projector, snapshot: unmuted)

    let rulesV1 = try FilterRuleSet.compile([
      FilterRule(
        id: "warn-first", order: 0,
        expression: FilterExpression(kind: .keyword, source: "First"), fields: .text,
        action: .warn)
    ]).get()
    _ = try await store.confirmPostInteraction(
      .bookmark, value: true, outcome: .applied, post: PostIdentity(postID: "p-0"), account: owner)
    let afterBookmark = try await store.snapshot(binding)
    #expect(afterBookmark.postInteractionDelta != nil)
    let withNewFilters = try await measureProjection(
      projector, snapshot: afterBookmark, filters: rulesV1)
    #expect(withNewFilters.counts[.projectedEntry] == 3)
    #expect(
      withNewFilters.rows
        == (try await TimelineProjector().project(afterBookmark, filters: rulesV1)))

    // 3. Untracked snapshot (contentRevision == 0) and missing-hint snapshot fall back to full.
    var untracked = afterBookmark
    untracked.contentRevision = 0
    let untrackedProjected = try await measureProjection(
      projector, snapshot: untracked, filters: rulesV1)
    #expect(untrackedProjected.counts[.projectedEntry] == 3)

    // Re-prime lastProjection, then strip hint while bumping revision.
    _ = try await measureProjection(projector, snapshot: afterBookmark, filters: rulesV1)
    var noHint = afterBookmark
    noHint.contentRevision &+= 1
    noHint.postInteractionDelta = nil
    let noHintProjected = try await measureProjection(
      projector, snapshot: noHint, filters: rulesV1)
    #expect(noHintProjected.counts[.projectedEntry] == 3)

    // 4. Account switch and rebind on the same projector fall back cleanly.
    let otherOwner = AccountRef(id: AccountID(userID: "other-account"), sessionGeneration: 1)
    let otherQuery = QueryIdentity(account: otherOwner.id, timeline: .home)
    let otherBinding = try await store.bind(slotID: slotID, query: otherQuery, account: otherOwner)
    try await commitPosts(
      [
        (entryID: "e-0", postID: "p-0", text: "Other account post", feedback: nil),
        (entryID: "e-1", postID: "p-1", text: "Other second post", feedback: nil),
      ],
      query: otherQuery, account: otherOwner, binding: otherBinding, store: store)
    _ = try await store.confirmPostInteraction(
      .like, value: true, outcome: .applied, post: PostIdentity(postID: "p-0"),
      account: otherOwner)
    let otherLiked = try await store.snapshot(otherBinding)
    #expect(otherLiked.postInteractionDelta != nil)
    let afterAccountSwitch = try await measureProjection(
      projector, snapshot: otherLiked, filters: rulesV1)
    #expect(afterAccountSwitch.counts[.projectedEntry] == 2)
    #expect(
      afterAccountSwitch.rows
        == (try await TimelineProjector().project(otherLiked, filters: rulesV1)))

    // 5. Duplicate EntryIdentity in state.entries conservatively falls back to full projection.
    let dupQuery = QueryIdentity(account: otherOwner.id, timeline: .bookmarks)
    let dupBinding = TimelineBinding(
      slotID: UUID(), identity: UUID(), query: dupQuery, account: otherOwner)
    let dupPostID = PostIdentity(postID: "dup-p")
    let dupOtherID = PostIdentity(postID: "dup-other")
    var dupRecord1 = PostRecord(id: dupPostID)
    dupRecord1.content = .plain(
      TextDocument(rawText: "Dup 1", textRevision: "d1", indexUnit: .unicodeScalar))
    dupRecord1.counts = [.likes: 1]
    var dupRecord2 = PostRecord(id: dupOtherID)
    dupRecord2.content = .plain(
      TextDocument(rawText: "Dup 2", textRevision: "d2", indexUnit: .unicodeScalar))
    dupRecord2.counts = [.likes: 3]
    var dupViewer1 = ViewerState(account: otherOwner.id)
    dupViewer1.fields = [.liked: false]
    var dupViewer2 = ViewerState(account: otherOwner.id)
    dupViewer2.fields = [.liked: false]
    var dupState = TimelineState(query: dupQuery)
    dupState.entries = [
      TimelineEntry(
        id: EntryIdentity(query: dupQuery, entryID: "same-id"), sortIndex: "2",
        content: .item(.post(.present(dupPostID), repost: nil))),
      TimelineEntry(
        id: EntryIdentity(query: dupQuery, entryID: "same-id"), sortIndex: "1",
        content: .item(.post(.present(dupOtherID), repost: nil))),
    ]
    let dupBefore = TimelineSnapshot(
      binding: dupBinding, state: dupState,
      posts: [
        dupPostID: PostProjection(post: dupRecord1, viewer: dupViewer1),
        dupOtherID: PostProjection(post: dupRecord2, viewer: dupViewer2),
      ],
      users: [:], contentRevision: 1)
    var dupRecord1Liked = dupRecord1
    dupRecord1Liked.counts = [.likes: 2]
    var dupViewer1Liked = dupViewer1
    dupViewer1Liked.fields = [.liked: true]
    let dupAfter = TimelineSnapshot(
      binding: dupBinding, state: dupState,
      posts: [
        dupPostID: PostProjection(post: dupRecord1Liked, viewer: dupViewer1Liked),
        dupOtherID: PostProjection(post: dupRecord2, viewer: dupViewer2),
      ],
      users: [:], contentRevision: 2,
      postInteractionDelta: TimelinePostInteractionDelta(
        previousContentRevision: 1, post: dupPostID))
    let dupProjector = TimelineProjector()
    _ = try await measureProjection(dupProjector, snapshot: dupBefore)
    let dupAfterLike = try await measureProjection(dupProjector, snapshot: dupAfter)
    #expect(dupAfterLike.counts[.projectedEntry] == 2)
    #expect(dupAfterLike.rows == (try await TimelineProjector().project(dupAfter)))

    // 6. Notification timeline conservatively falls back to full projection.
    let notifQuery = QueryIdentity(account: otherOwner.id, timeline: .notifications)
    let notifBinding = try await store.bind(slotID: UUID(), query: notifQuery, account: otherOwner)
    let notifTicket = try await store.begin(.refresh, binding: notifBinding)
    var notifDelta = EntityDelta()
    var notifTarget = PostPatch(id: dupPostID)
    notifTarget.content = .value(
      .plain(TextDocument(rawText: "Notif target", textRevision: "nt", indexUnit: .unicodeScalar)))
    notifTarget.counts = [.likes: .value(1)]
    notifDelta.posts = [notifTarget]
    notifDelta.postViewers = [
      PostViewerPatch(account: otherOwner.id, post: dupPostID, fields: [.liked: .value(false)])
    ]
    let notifEntries = [
      TimelineEntry(
        id: EntryIdentity(query: notifQuery, entryID: "n-0"), sortIndex: "2",
        content: .item(
          .notification(
            TimelineNotification(
              id: "n-0", icon: nil,
              message: TextDocument(
                rawText: "Someone liked", textRevision: "n0", indexUnit: .unicodeScalar),
              targets: [.present(dupPostID)])))),
      TimelineEntry(
        id: EntryIdentity(query: notifQuery, entryID: "n-1"), sortIndex: "1",
        content: .item(.post(.present(dupPostID), repost: nil))),
    ]
    let notifLease = RequestLease(
      credential: CredentialRef(account: otherOwner, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: notifTicket.generation)
    try await store.commit(
      NormalizedBatch(
        entities: notifDelta,
        patch: TimelinePatch(
          query: notifQuery, direction: .refresh, instructions: [.add(notifEntries)], cursors: [:]),
        issues: []),
      ticket: notifTicket, lease: notifLease)
    let notifProjector = TimelineProjector()
    _ = try await measureProjection(
      notifProjector, snapshot: try await store.snapshot(notifBinding))
    _ = try await store.confirmPostInteraction(
      .like, value: true, outcome: .applied, post: dupPostID, account: otherOwner)
    let notifLiked = try await store.snapshot(notifBinding)
    let notifAfterLike = try await measureProjection(notifProjector, snapshot: notifLiked)
    #expect(notifAfterLike.counts[.projectedEntry] == 2)
    #expect(notifAfterLike.rows == (try await TimelineProjector().project(notifLiked)))
  }
}
