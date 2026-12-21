import CoreGraphics
import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPlatform
import RoostText
import SwiftUI
import Testing
import UIKit

@testable import RoostPersistence
@testable import RoostUI

private actor ReplyBarScriptedSource: TimelineDataSource {
  private let fixture: (QueryIdentity, [TimelineEntry], EntityDelta)

  init(_ query: QueryIdentity, _ entries: [TimelineEntry], _ delta: EntityDelta) {
    fixture = (query, entries, delta)
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    let query = ticket.binding.query
    let found = query == fixture.0
    let batch = NormalizedBatch(
      entities: found ? fixture.2 : EntityDelta(),
      patch: TimelinePatch(
        query: query, direction: ticket.direction,
        instructions: [.clear, .add(found ? fixture.1 : [])]),
      issues: [])
    let lease = RequestLease(
      credential: CredentialRef(
        account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: ticket.generation)
    return TimelineReadDelivery(batch: batch, lease: lease, receivedAt: Date())
  }

  func validate(_ lease: RequestLease) {}
  func release(_ lease: RequestLease) {}
}

private actor ReplyBarStubImages: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) async throws -> LoadedImage {
    throw ImageLoadError.unavailable
  }
}

/// A post page in a stack, as a tab shows one, with an editor to open and the tab's room for a
/// page's bottom bar.
@MainActor private struct ReplyBarHostView: View {
  let query: QueryIdentity
  let account: AccountRef
  let reader: TimelineReader
  let preferences: PreferencesModel
  let pool: InlinePlaybackPool
  let clearance: BottomBarClearance
  var translator: SharedPostTranslator?
  @State private var focalTranslation = PostTranslationModel()

  var body: some View {
    NavigationStack {
      TimelinePageView(
        query: query, account: account, reader: reader, images: ReplyBarStubImages(),
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false)
      )
      .navigationTitle("Post")
      .navigationBarTitleDisplayMode(.inline)
    }
    .transformEnvironment(\.readingServices) {
      $0.preferences = preferences
      $0.postTranslator = translator
      $0.inlinePlaybackPool = pool
    }
    .transformEnvironment(\.postActions) { $0.compose = ComposeOpener(open: { _, _ in }) }
    .transformEnvironment(\.postContext) {
      $0.bottomBarClearance = clearance
      if query.timeline == .post, let id = query.owner {
        $0.focalPostTranslation = FocalPostTranslation(
          owner: account, post: PostIdentity(postID: id), model: focalTranslation)
      }
    }
    .environment(
      \.timelineFilters,
      TimelineFilters(account: account.id, revision: 1, rules: .empty, settled: true)
    )
    .environment(\.networkPath, NetworkPathState(generation: 1, isSatisfied: true))
    .environment(\.scenePhase, .active)
    .environment(\.timelineOverlayPresented, false)
  }
}

@Suite(.serialized)
@MainActor
struct ReplyBarInsetTests {
  private let owner = AccountRef(id: AccountID(userID: "reply-bar-inset"), sessionGeneration: 1)

  private func controllers(in root: UIViewController) -> [TimelineCollectionViewController] {
    var found: [TimelineCollectionViewController] = []
    if let controller = root as? TimelineCollectionViewController { found.append(controller) }
    for child in root.children { found.append(contentsOf: controllers(in: child)) }
    return found
  }

  /// The focused post first, then its replies, longer together than the screen.
  private func makeConversation(query: QueryIdentity, focal: String, replies: Int)
    -> ([TimelineEntry], EntityDelta)
  {
    let authorID = UserIdentity(userID: "reply-bar-author")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Author")
    author.username = .value("reply_bar_author")
    var entries: [TimelineEntry] = []
    var posts: [PostPatch] = []
    for index in 0...replies {
      let postID = PostIdentity(postID: index == 0 ? focal : "reply-\(index)")
      var patch = PostPatch(id: postID)
      patch.author = .value(authorID)
      patch.createdAt = .value(Date(timeIntervalSince1970: 1_700_000_000 + Double(index * 60)))
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: "[#\(index)] " + String(repeating: "A reply long enough to wrap. ", count: 5),
            textRevision: "rev-1", indexUnit: .utf16)))
      posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "entry-\(index)"),
          sortIndex: String(200_000 - index),
          content: .item(.post(.present(postID), repost: nil))))
    }
    var delta = EntityDelta()
    delta.users = [author]
    delta.posts = posts
    return (entries, delta)
  }

  private struct StubTranslator: PostTranslating {
    func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
      -> RoostDomain.Translation
    {
      // Keep a one-line quote on one line. Growing it can push a visible, already
      // translated row below the viewport and make it look like a speculative read.
      let text =
        request.post.postID.hasPrefix("quote-")
        ? "Translated quote" : String(repeating: "Translated reply long enough to wrap. ", count: 4)
      return RoostDomain.Translation(
        sourceRevision: request.textRevision,
        text: request.sourceText ?? text,
        detectedSource: "en", provider: request.providerKey)
    }
  }

  enum ReadingScene: Sendable { case home, detail, article }

  @Test(.timeLimit(.minutes(1)), arguments: [ReadingScene.home, .detail, .article])
  func translatesBelowTheViewportBeforeScrolling(page: ReadingScene) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      RoostCacheDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let focal = "translation-focal"
    let query =
      page != .home
      ? QueryIdentity(account: owner.id, timeline: .post, owner: focal)
      : QueryIdentity(account: owner.id, timeline: .home, sort: "latest")
    let (entries, fixture) = makeConversation(query: query, focal: focal, replies: 24)
    var delta = fixture
    if page == .article {
      let blocks = (0..<24).map { index in
        ArticleBlock(
          id: "block-\(index)", kind: .paragraph,
          text: TextDocument(
            rawText: "[\(index)] "
              + String(repeating: "An English article about gardening. ", count: 7),
            textRevision: "block-\(index)", indexUnit: .utf16),
          media: [], sources: [])
      }
      let article = ArticlePreview(
        id: "article", title: "Gardening", preview: nil,
        body: ArticleBody(blocks: blocks, cover: nil), readingStatus: .full)
      delta.posts[0].articlePreview = .value(article)
    } else if page == .home {
      for index in fixture.posts.indices {
        let id = PostIdentity(postID: "quote-\(index)")
        var quote = PostPatch(id: id)
        quote.author = fixture.posts[index].author
        quote.translatable = .value(true)
        quote.content = .value(
          .plain(
            TextDocument(
              rawText: "Quoted text \(index)", textRevision: "v1", indexUnit: .utf16)))
        delta.posts[index].quote = .value(.present(id))
        delta.posts.append(quote)
      }
    }
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: ReplyBarScriptedSource(query, entries, delta))
    let persistence = try await PersistenceActor.open(inMemory: true)
    let store = PreferenceStore(persistence: persistence)
    _ = try await store.write("zh-Hans", key: .translationTargetLanguage, scope: .device)
    if page == .detail {
      _ = try await store.write("on", key: .autoTranslateReplies, scope: .device)
    }
    let prefs = PreferencesModel(store: store)
    await prefs.loadDevice()
    let translator = SharedPostTranslator(source: StubTranslator())
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: ReplyBarHostView(
        query: query, account: owner, reader: reader, preferences: prefs,
        pool: InlinePlaybackPool(), clearance: BottomBarClearance(), translator: translator))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    func controller() -> TimelineCollectionViewController? {
      controllers(in: host).first { $0.currentInput?.query == query }
    }
    try await waitForNativeFrame { (controller()?.appliedItems.count ?? 0) >= 20 }
    let list = try #require(controller())
    if page == .article {
      try await verifyParagraphWindow(list: list, prefs: prefs, translator: translator)
      return
    }
    func belowScreen(quotes: Bool = false) -> [PostTranslationRequest] {
      list.appliedItems.compactMap { item in
        guard let frame = list.layout.frame(for: item),
          frame.minY >= list.visibleContentRect().maxY,
          case .row(let payload) = list.appliedContents[item],
          case .post(let post) = payload.row.children.first?.content
        else { return nil }
        if quotes {
          guard let quote = post.quote else { return nil }
          return QuoteTranslationSnapshot.askedInput(
            quote: quote, owner: post.owner, previewOnly: false, history: false,
            preferences: prefs, translationSettings: nil, manual: false
          ).request
        }
        return PostTranslationSnapshot.askedInput(
          post: post, expanded: false, previewOnly: false, focalTranslation: nil,
          preferences: prefs, translationSettings: nil, manual: false
        ).request
      }
    }
    try await waitForNativeFrame { !list.collectionView.visibleCells.isEmpty }
    func verifyWindow(quotes: Bool) async throws {
      try #require(belowScreen(quotes: quotes).count > 5)
      do {
        try await waitForNativeFrame {
          let upcoming = belowScreen(quotes: quotes)
          return upcoming.count > 5
            && upcoming.prefix(5).allSatisfy { translator.cachedTranslation(for: $0) != nil }
        }
      } catch {
        let warm = belowScreen(quotes: quotes).prefix(6).map {
          translator.cachedTranslation(for: $0) != nil
        }
        Issue.record("Unexpected prefetch window for quotes=\(quotes): \(warm)")
        throw error
      }
    }
    try await verifyWindow(quotes: false)
    if page == .home {
      try await verifyWindow(quotes: true)
      let sixthQuote = try #require(belowScreen(quotes: true).dropFirst(5).first)
      #expect(translator.cachedTranslation(for: sixthQuote) == nil)
    }
    let sixth = try #require(belowScreen().dropFirst(5).first)
    #expect(translator.cachedTranslation(for: sixth) == nil)
    prefs.set(.translateAhead, value: "off")
    try await waitForNativeFrame { list.currentInput?.environment.translationAhead == nil }
    #expect(prefs.automaticTranslation)
    // With prefetch off, newly visible posts still translate. The next window stays cold.
    list.collectionView.scrollToItem(
      at: IndexPath(item: 15, section: 0), at: .top, animated: false)
    try await waitForNativeFrame {
      list.collectionView.visibleCells.contains { cell in
        guard let native = cell as? TimelineNativePostCell,
          let id = native.post?.id?.postID, id == "reply-15",
          let snapshot = native.cachedTranslationSnapshot
        else { return false }
        return snapshot.shownTranslation != nil
      }
    }
    try await Task.sleep(for: .milliseconds(550))
    let next = try #require(belowScreen().first)
    #expect(translator.cachedTranslation(for: next) == nil)
    if page == .home {
      let nextQuote = try #require(belowScreen(quotes: true).first)
      #expect(translator.cachedTranslation(for: nextQuote) == nil)
    }
  }

  private func verifyParagraphWindow(
    list: TimelineCollectionViewController, prefs: PreferencesModel,
    translator: SharedPostTranslator
  ) async throws {
    let settings = try #require(AutomaticTranslationSettings(prefs, nil))
    func paragraphs(visible: Bool = false) -> [ArticleTranslationPlan] {
      list.appliedItems.compactMap { item in
        guard let frame = list.layout.frame(for: item),
          visible
            ? list.visibleContentRect().contains(CGPoint(x: frame.midX, y: frame.midY))
            : frame.minY >= list.visibleContentRect().maxY,
          case .articleBlock(let payload) = list.appliedContents[item]
        else { return nil }
        return ArticleTranslationPlan(
          post: payload.post, block: payload.block, rendered: payload.rendered, settings: settings)
      }
    }
    try await waitForNativeFrame {
      let next = paragraphs()
      guard next.count > 3, let reading = paragraphs(visible: true).first else { return false }
      for plan in [reading] + next.prefix(3) {
        guard let request = await plan.request(), translator.cachedTranslation(for: request) != nil
        else { return false }
      }
      return true
    }
    let fourth = try #require(await paragraphs().dropFirst(3).first?.request())
    #expect(translator.cachedTranslation(for: fourth) == nil)
    let posts = list.appliedItems.compactMap { id -> PostRowModel? in
      guard case .row(let payload) = list.appliedContents[id],
        case .post(let post) = payload.row.children.first?.content
      else { return nil }
      return post
    }
    let reply = try #require(posts.first { $0.id?.postID == "reply-1" })
    let request = try #require(
      PostTranslationSnapshot.askedInput(
        post: reply, expanded: false, previewOnly: false, focalTranslation: nil,
        preferences: prefs, translationSettings: nil, manual: false
      ).request)
    #expect(translator.cachedTranslation(for: request) == nil)
  }

  @Test func historyReusesAnExactTranslationAfterRestart() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      RoostCacheDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let persistence = try await PersistenceActor.open(inMemory: true)
    let prefs = PreferencesModel(store: PreferenceStore(persistence: persistence))
    await prefs.loadDevice()
    let entry = ReadingHistoryEntry(
      id: PostIdentity(postID: "saved"), lastObservedAt: .now, observationOrder: 1,
      content: .init(text: "Saved post", authorName: nil, authorHandle: nil, kinds: [.text]),
      status: .saved)
    let lookup = try #require(
      HistoryTranslationLookup(
        entry: entry, account: owner,
        settings: AutomaticTranslationSettings(prefs, nil, ahead: false)))
    let first = SharedPostTranslator(
      source: StubTranslator(), persistentCache: PersistentTranslationCache(root: root))
    let value = try await first.translate(lookup.request)
    RoostCacheDatabase.close(root: root)
    let second = SharedPostTranslator(
      source: StubTranslator(), persistentCache: PersistentTranslationCache(root: root))
    #expect(second.cachedTranslation(for: lookup.request) == nil)
    #expect(await lookup.read(from: second) == value.text)
    await second.clearAllCache()
    #expect(await lookup.read(from: second) == nil)
  }

  @Test(.timeLimit(.minutes(1)))
  func theLastReplyScrollsClearOfTheReplyBar() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      RoostCacheDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let focal = "reply-bar-focal"
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: focal)
    let (entries, delta) = makeConversation(query: query, focal: focal, replies: 14)
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: ReplyBarScriptedSource(query, entries, delta))
    let persistence = try await PersistenceActor.open(inMemory: true)
    let prefs = PreferencesModel(store: PreferenceStore(persistence: persistence))
    await prefs.loadDevice()
    let clearance = BottomBarClearance()

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: ReplyBarHostView(
        query: query, account: owner, reader: reader, preferences: prefs,
        pool: InlinePlaybackPool(), clearance: clearance))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    func controller() -> TimelineCollectionViewController? {
      controllers(in: host).first { $0.currentInput?.query == query }
    }
    // The focused post is known, so the bar is there and has told the tab its height.
    try await waitForNativeFrame {
      guard let c = controller() else { return false }
      return (c.currentInput?.rows.count ?? 0) >= 10 && clearance.height > 0
    }
    for _ in 0..<4 { try await nextNativeFrame() }
    let barHeight = clearance.height
    // A 44 pt capsule with its padding above and below.
    #expect(barHeight >= ReadingStyle.minimumTap)

    let collection = try #require(controller()).collectionView
    #expect(collection.adjustedContentInset.bottom >= barHeight - 0.5)

    // Scrolled to the end, the last reply ends above the bar. Rows below the screen size
    // themselves as they come in, so the end is found again until it stays put.
    var previousEnd = CGFloat.nan
    for _ in 0..<12 {
      collection.layoutIfNeeded()
      let end = max(
        -collection.adjustedContentInset.top,
        collection.contentSize.height - collection.bounds.height
          + collection.adjustedContentInset.bottom)
      if abs(end - previousEnd) < 0.5 { break }
      previousEnd = end
      collection.setContentOffset(CGPoint(x: 0, y: end), animated: false)
      for _ in 0..<2 { try await nextNativeFrame() }
    }
    collection.layoutIfNeeded()
    let last = collection.numberOfItems(inSection: collection.numberOfSections - 1) - 1
    let attributes = try #require(
      collection.layoutAttributesForItem(
        at: IndexPath(item: last, section: collection.numberOfSections - 1)))
    let lastBottom = collection.convert(attributes.frame, to: window).maxY
    let barTop = window.bounds.maxY - window.safeAreaInsets.bottom - barHeight
    #expect(lastBottom <= barTop + 0.5)
  }
}
