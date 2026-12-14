import Foundation
import Observation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostText
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

private actor QuoteTestImages: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) throws -> LoadedImage { throw ImageLoadError.unavailable }
}

private actor QuoteFeedSource: TimelineDataSource {
  private let entries: [TimelineEntry]
  private let delta: EntityDelta
  init(entries: [TimelineEntry], delta: EntityDelta) {
    self.entries = entries
    self.delta = delta
  }
  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    let batch = NormalizedBatch(
      entities: delta,
      patch: TimelinePatch(
        query: ticket.binding.query, direction: ticket.direction,
        instructions: [.add(entries)]), issues: [])
    let lease = RequestLease(
      credential: CredentialRef(
        account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: ticket.generation)
    return TimelineReadDelivery(batch: batch, lease: lease, receivedAt: Date())
  }
  func validate(_ lease: RequestLease) {}
  func release(_ lease: RequestLease) {}
}

@MainActor @Observable private final class QuoteHarnessState {
  var width: CGFloat = 340
  var textSize: ReadingTextSize = .standard
  var dynamicType: DynamicTypeSize = .large
  var openedRoutes: [AppRoute] = []
}

@MainActor @Observable private final class RecycledRowHarnessState {
  var generation = 0
}

private struct RecycledRowHarnessView: View {
  let post: PostRowModel
  let entry1: EntryIdentity
  let entry2: EntryIdentity
  let rowState: TimelineRowStateStore
  let preferences: PreferencesModel
  let state: RecycledRowHarnessState

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 24) {
        TimelinePostView(
          post: post, images: QuoteTestImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          openMedia: { _, _ in },
          entry: entry1, child: "c1"
        )
        TimelinePostView(
          post: post, images: QuoteTestImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          openMedia: { _, _ in },
          entry: entry2, child: "c1"
        )
        // A preview sharing the same environment must never read or write the page store.
        TimelinePostView(
          post: post, images: QuoteTestImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          previewOnly: true, openMedia: { _, _ in },
          entry: entry1, child: "c1"
        )
      }
      .id(state.generation)
      .frame(width: 340, alignment: .leading)
      .padding(16)
    }
    .transformEnvironment(\.readingServices) { $0.preferences = preferences }
    .transformEnvironment(\.postContext) { $0.rowState = rowState }
  }
}

private struct SingleQuoteHarnessView: View {
  let post: PostRowModel
  let preferences: PreferencesModel
  let state: QuoteHarnessState
  var body: some View {
    ScrollView {
      TimelinePostView(
        post: post, images: QuoteTestImages(),
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
        openMedia: { _, _ in }
      )
      .frame(width: state.width, alignment: .leading)
      .padding(16)
    }
    .readingTypography(state.textSize)
    .environment(\.dynamicTypeSize, state.dynamicType)
    .environment(\.openRoute, RouteOpener { state.openedRoutes.append($0) })
    .transformEnvironment(\.readingServices) { $0.preferences = preferences }
  }
}

@Suite(.serialized) @MainActor struct QuoteExpansionAppTests {
  private let owner = AccountRef(id: AccountID(userID: "quote-reader"), sessionGeneration: 1)

  private func controls(in view: UIView, id: String) -> [BoundedPostControl] {
    var result: [BoundedPostControl] = []
    if let control = view as? BoundedPostControl, control.accessibilityIdentifier == id {
      result.append(control)
    }
    for subview in view.subviews {
      result.append(contentsOf: controls(in: subview, id: id))
    }
    return result
  }

  private func findScrollView(in view: UIView) -> UIScrollView? {
    if let scroll = view as? UIScrollView, scroll.bounds.height > 150 { return scroll }
    return view.subviews.lazy.compactMap(findScrollView).first
  }

  private func makePost(
    postID: String, bodyText: String, quoteID: String, quoteText: String,
    quoteHasMedia: Bool = false
  ) -> PostRowModel {
    let media: [Media] =
      quoteHasMedia
      ? [
        Media(
          id: .remote("q-media-\(quoteID)"), kind: .image,
          previewURL: URL(string: "https://pbs.twimg.com/media/sample.jpg"), alt: "Quote photo",
          width: 400, height: 300, durationMilliseconds: nil, variants: [])
      ] : []
    var quoteAttr = AttributedString(quoteText)
    if let linkRange = quoteAttr.range(of: "https://example.invalid/doc") {
      quoteAttr[linkRange].link = URL(string: "https://example.invalid/doc")
    }
    let quote = QuoteRowModel(
      id: PostIdentity(postID: quoteID), author: "Quoted Author", text: quoteAttr,
      available: true, username: "quoted_author", media: media)
    return PostRowModel(
      id: PostIdentity(postID: postID), owner: owner, revision: 1,
      author: UserRowModel(
        id: UserIdentity(userID: "author-1"), name: "Main Author", username: "main_author",
        avatar: nil, bio: nil, followers: nil, following: nil, available: true),
      text: AttributedString(bodyText), createdAt: nil, counts: [:], media: [], quote: quote,
      repostedBy: nil, article: nil, available: true)
  }

  @Test(.timeLimit(.minutes(1)))
  func longQuoteExpandsIndependentlyOfBodyRespectsWidthTextSizeAccessibilityAndHitBounds()
    async throws
  {
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    preferences.set(.collapseLongPosts, value: "on")
    preferences.set(.postLineLimit, value: "4")
    await preferences.flush()

    let longBody = (1...12).map { "Outer post body line \($0) with enough words." }.joined(
      separator: "\n")
    let longQuote =
      "Quoted opening with https://example.invalid/doc link.\n"
      + (1...10).map { "Quoted detail line \($0) explaining the context thoroughly." }.joined(
        separator: "\n")
    let shortQuote = "Short quote fits in two lines."

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let state = QuoteHarnessState()
    let host = UIHostingController(
      rootView: SingleQuoteHarnessView(
        post: makePost(
          postID: "p-short-q", bodyText: "Short outer body.", quoteID: "q-short",
          quoteText: shortQuote),
        preferences: preferences, state: state))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }

    // 1. Short quote shows no redundant quote-expand control.
    for _ in 0..<6 {
      await Task.yield()
      host.view.layoutIfNeeded()
    }
    #expect(controls(in: host.view, id: "quote-expand").isEmpty)

    // 2. Long body + long quote with media: both controls exist independently with >= 44 pt hit area.
    host.rootView = SingleQuoteHarnessView(
      post: makePost(
        postID: "p-long-q", bodyText: longBody, quoteID: "q-long", quoteText: longQuote,
        quoteHasMedia: true),
      preferences: preferences, state: state)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return self.controls(in: host.view, id: "post-expand").count == 1
        && self.controls(in: host.view, id: "quote-expand").count == 1
    }
    let postExpand = try #require(controls(in: host.view, id: "post-expand").first)
    let quoteExpand = try #require(controls(in: host.view, id: "quote-expand").first)
    #expect(postExpand !== quoteExpand && postExpand.bounds.height >= 44)
    #expect(quoteExpand.bounds.width >= 44 && quoteExpand.bounds.height >= 44)
    #expect(
      host.view.hitTest(
        quoteExpand.convert(
          CGPoint(x: quoteExpand.bounds.midX, y: quoteExpand.bounds.midY),
          to: host.view), with: nil) === quoteExpand)

    // Expanding quote does NOT expand outer body and does NOT open quote or post.
    let showLessTitle = String(localized: "Show less")
    let showMoreTitle = String(localized: "Show more")
    let quoteBeforeY = quoteExpand.convert(quoteExpand.bounds, to: host.view).minY
    quoteExpand.sendActions(for: .touchUpInside)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard let expandedQuote = self.controls(in: host.view, id: "quote-expand").first else {
        return false
      }
      return expandedQuote.currentTitle == showLessTitle
        && expandedQuote.convert(expandedQuote.bounds, to: host.view).minY > quoteBeforeY + 40
    }
    #expect(state.openedRoutes.isEmpty)
    #expect(controls(in: host.view, id: "post-expand").first?.currentTitle == showMoreTitle)

    // Expanding outer body keeps the quote expanded; collapsing the quote leaves the body expanded.
    let postExpandNow = try #require(controls(in: host.view, id: "post-expand").first)
    postExpandNow.sendActions(for: .touchUpInside)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return self.controls(in: host.view, id: "post-expand").first?.currentTitle == showLessTitle
    }
    #expect(controls(in: host.view, id: "quote-expand").first?.currentTitle == showLessTitle)

    let quoteCollapseNow = try #require(controls(in: host.view, id: "quote-expand").first)
    quoteCollapseNow.sendActions(for: .touchUpInside)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return self.controls(in: host.view, id: "quote-expand").first?.currentTitle == showMoreTitle
    }
    #expect(controls(in: host.view, id: "post-expand").first?.currentTitle == showLessTitle)

    // 3. Accessibility Dynamic Type renders full quoted text with no collapse control.
    state.dynamicType = .accessibility5
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return self.controls(in: host.view, id: "quote-expand").isEmpty
    }

    // 4. Medium quote transitions from no control (wide/standard) to collapsible (narrow/extraLarge).
    state.dynamicType = .large
    state.width = 480
    state.textSize = .standard
    let mediumQuote =
      "Medium quoted sentence that wraps to three lines when wide, but expands past four lines when narrower or larger."
      + " Adding a second sentence ensures wrapping changes clearly across widths and text sizes."
    host.rootView = SingleQuoteHarnessView(
      post: makePost(
        postID: "p-med-q", bodyText: "Outer.", quoteID: "q-med", quoteText: mediumQuote),
      preferences: preferences, state: state)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return self.controls(in: host.view, id: "quote-expand").isEmpty
    }
    state.width = 240
    state.textSize = .extraLarge
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return self.controls(in: host.view, id: "quote-expand").count == 1
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func nearBottomLongQuoteAndRepeatedPostOccurrencesKeepAnchorAndIndependentState() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let homeQuery = QueryIdentity(account: owner.id, timeline: .home, sort: "ranked")
    let store = TimelineStore()

    let quotedID = PostIdentity(postID: "shared-quoted-long")
    var quotedPatch = PostPatch(id: quotedID)
    quotedPatch.author = .value(UserIdentity(userID: "quoted-user"))
    quotedPatch.content = .value(
      .plain(
        TextDocument(
          rawText: (1...12).map { "Shared long quoted line \($0) for timeline occurrence test." }
            .joined(separator: "\n"),
          textRevision: "q-long-rev", indexUnit: .utf16)))
    var quotedUser = UserPatch(id: UserIdentity(userID: "quoted-user"), fetchedAt: Date())
    quotedUser.name = .value("Quoted Person")
    quotedUser.username = .value("quoted_person")

    let sharedHostPostID = PostIdentity(postID: "post-with-long-quote")
    var sharedHostPatch = PostPatch(id: sharedHostPostID)
    sharedHostPatch.content = .value(
      .plain(
        TextDocument(rawText: "Short wrapper post.", textRevision: "host-rev", indexUnit: .utf16)))
    sharedHostPatch.quote = .value(.present(quotedID))

    var entries: [TimelineEntry] = []
    var posts: [PostPatch] = [quotedPatch, sharedHostPatch]
    for index in 0..<18 {
      if index == 4 || index == 5 {
        // Two distinct timeline occurrences of the exact same quoting post.
        entries.append(
          TimelineEntry(
            id: EntryIdentity(query: homeQuery, entryID: "entry-\(index)"),
            sortIndex: String(500 - index),
            content: .item(.post(.present(sharedHostPostID), repost: nil))))
      } else {
        let id = PostIdentity(postID: "filler-\(index)")
        var patch = PostPatch(id: id)
        patch.content = .value(
          .plain(
            TextDocument(
              rawText: "Filler post \(index).", textRevision: "f-\(index)", indexUnit: .utf16)))
        posts.append(patch)
        entries.append(
          TimelineEntry(
            id: EntryIdentity(query: homeQuery, entryID: "entry-\(index)"),
            sortIndex: String(500 - index),
            content: .item(.post(.present(id), repost: nil))))
      }
    }
    var delta = EntityDelta()
    delta.posts = posts
    delta.users = [quotedUser]
    let reader = TimelineReader(
      store: store, cache: cache, source: QuoteFeedSource(entries: entries, delta: delta))
    let model = TimelinePageModel()
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    preferences.set(.collapseLongPosts, value: "on")
    await preferences.flush()

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: homeQuery, account: owner, reader: reader, images: QuoteTestImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          model: model)
      }
      .transformEnvironment(\.readingServices) { $0.preferences = preferences }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }

    func waitStage(
      _ label: @autoclosure () -> String, _ condition: @escaping @MainActor () -> Bool
    ) async throws {
      do {
        try await waitForNativeFrame(condition)
      } catch {
        Issue.record("Timed out at stage: \(label())")
        throw error
      }
    }

    try await waitStage("initial rows (count=\(model.rows.count))") {
      host.view.layoutIfNeeded()
      return model.rows.count == 18 && self.findScrollView(in: host.view) != nil
    }
    let scroll = try #require(findScrollView(in: host.view))
    // Scroll down until both repeated quote occurrences (entries 4 & 5) are materialized.
    var offset: CGFloat = 120
    for _ in 0..<8 {
      scroll.setContentOffset(
        CGPoint(x: 0, y: -scroll.adjustedContentInset.top + offset), animated: false)
      for _ in 0..<4 {
        await Task.yield()
        host.view.layoutIfNeeded()
      }
      if controls(in: host.view, id: "quote-expand").count >= 2 { break }
      offset += 80
    }
    try await waitStage(
      "two quote-expand buttons visible (found=\(self.controls(in: host.view, id: "quote-expand").count))"
    ) {
      host.view.layoutIfNeeded()
      return self.controls(in: host.view, id: "quote-expand").count >= 2
    }

    let beforeOffset = scroll.contentOffset.y + scroll.adjustedContentInset.top
    let beforeAnchor = model.currentViewport
    let sortedButtons = controls(in: host.view, id: "quote-expand").sorted {
      $0.convert($0.bounds, to: scroll).minY < $1.convert($1.bounds, to: scroll).minY
    }
    #expect(sortedButtons.count >= 2)
    let firstOccurrenceButton = sortedButtons[0]
    firstOccurrenceButton.sendActions(for: .touchUpInside)

    let showLessTitle = String(localized: "Show less")
    let showMoreTitle = String(localized: "Show more")
    try await waitStage("occurrence 1 expanded") {
      host.view.layoutIfNeeded()
      let current = self.controls(in: host.view, id: "quote-expand").sorted {
        $0.convert($0.bounds, to: scroll).minY < $1.convert($1.bounds, to: scroll).minY
      }
      return !current.isEmpty && current[0].currentTitle == showLessTitle
    }
    // Expanding occurrence 1 preserves top scroll offset & anchor.
    let afterExpandOffset = scroll.contentOffset.y + scroll.adjustedContentInset.top
    #expect(abs(afterExpandOffset - beforeOffset) <= 1.5)
    #expect(model.currentViewport?.entryID == beforeAnchor?.entryID)

    // Verify occurrence 2 of the exact same quoting post stayed collapsed independently
    // (scrolling slightly down if expanding occurrence 1 pushed occurrence 2 past the lazy fold).
    var visibleButtons = controls(in: host.view, id: "quote-expand").sorted {
      $0.convert($0.bounds, to: scroll).minY < $1.convert($1.bounds, to: scroll).minY
    }
    if visibleButtons.count < 2 {
      scroll.setContentOffset(
        CGPoint(x: 0, y: scroll.contentOffset.y + 180), animated: false)
      try await waitStage("occurrence 2 visible after scrolling down") {
        host.view.layoutIfNeeded()
        return self.controls(in: host.view, id: "quote-expand").count >= 2
      }
      visibleButtons = controls(in: host.view, id: "quote-expand").sorted {
        $0.convert($0.bounds, to: scroll).minY < $1.convert($1.bounds, to: scroll).minY
      }
      #expect(visibleButtons[0].currentTitle == showLessTitle)
      #expect(visibleButtons[1].currentTitle == showMoreTitle)
      scroll.setContentOffset(
        CGPoint(x: 0, y: -scroll.adjustedContentInset.top + beforeOffset), animated: false)
      try await waitStage("returned to occurrence 1 before collapse") {
        host.view.layoutIfNeeded()
        return !self.controls(in: host.view, id: "quote-expand").isEmpty
      }
    } else {
      #expect(visibleButtons[0].currentTitle == showLessTitle)
      #expect(visibleButtons[1].currentTitle == showMoreTitle)
    }

    // Collapsing occurrence 1 preserves scroll position cleanly.
    let occurrence1ToCollapse = try #require(
      controls(in: host.view, id: "quote-expand").sorted {
        $0.convert($0.bounds, to: scroll).minY < $1.convert($1.bounds, to: scroll).minY
      }.first)
    occurrence1ToCollapse.sendActions(for: .touchUpInside)
    try await waitStage("occurrence 1 collapsed") {
      host.view.layoutIfNeeded()
      let current = self.controls(in: host.view, id: "quote-expand").sorted {
        $0.convert($0.bounds, to: scroll).minY < $1.convert($1.bounds, to: scroll).minY
      }
      return !current.isEmpty && current[0].currentTitle == showMoreTitle
    }
    let afterCollapseOffset = scroll.contentOffset.y + scroll.adjustedContentInset.top
    #expect(abs(afterCollapseOffset - beforeOffset) <= 1.5)
  }

  @Test(.timeLimit(.minutes(1)))
  func expandedBodyQuoteSensitiveMediaAndCarouselSurviveRowRecreationAndIsolateOccurrences()
    async throws
  {
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    preferences.set(.collapseLongPosts, value: "on")
    preferences.set(.postLineLimit, value: "4")
    await preferences.flush()

    let longBody = (1...12).map { "Outer post body line \($0) with enough words." }.joined(
      separator: "\n")
    let longQuote = (1...10).map { "Quoted detail line \($0) explaining the context thoroughly." }
      .joined(separator: "\n")
    let media1 = Media(
      id: .remote("carousel-m1"), kind: .image,
      previewURL: URL(string: "https://pbs.twimg.com/media/m1.jpg"), alt: "Photo 1",
      width: 600, height: 400, durationMilliseconds: nil, variants: [])
    let media2 = Media(
      id: .remote("carousel-m2"), kind: .image,
      previewURL: URL(string: "https://pbs.twimg.com/media/m2.jpg"), alt: "Photo 2",
      width: 600, height: 400, durationMilliseconds: nil, variants: [])
    let quote = QuoteRowModel(
      id: PostIdentity(postID: "q-recycled"), author: "Quoted Author",
      text: AttributedString(longQuote), available: true, username: "quoted_author")
    let post = PostRowModel(
      id: PostIdentity(postID: "p-recycled"), owner: owner, revision: 1,
      author: UserRowModel(
        id: UserIdentity(userID: "author-1"), name: "Main Author", username: "main_author",
        avatar: nil, bio: nil, followers: nil, following: nil, available: true),
      text: AttributedString(longBody), createdAt: nil, counts: [:],
      media: [media1, media2], quote: quote, repostedBy: nil, article: nil, available: true,
      mediaWarning: PostMediaWarning(title: "Content warning", text: "Sensitive media"))

    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "ranked")
    let entry1 = EntryIdentity(query: query, entryID: "occ-1")
    let entry2 = EntryIdentity(query: query, entryID: "occ-2")
    let occ1PostKey = TimelineRowStateKey.entry(entry1, child: "c1", placement: .post(post.id))
    let rowState = TimelineRowStateStore()
    let harnessState = RecycledRowHarnessState()

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: RecycledRowHarnessView(
        post: post, entry1: entry1, entry2: entry2, rowState: rowState,
        preferences: preferences, state: harnessState))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }

    func sortedControls(id: String) -> [BoundedPostControl] {
      controls(in: host.view, id: id).sorted {
        $0.convert($0.bounds, to: host.view).minY < $1.convert($1.bounds, to: host.view).minY
      }
    }
    func horizontalCarousels(in view: UIView) -> [UIScrollView] {
      var result: [UIScrollView] = []
      if let scroll = view as? UIScrollView, scroll.contentSize.width > scroll.bounds.width + 10 {
        result.append(scroll)
      }
      for subview in view.subviews { result.append(contentsOf: horizontalCarousels(in: subview)) }
      return result
    }
    func waitStage(
      _ label: @autoclosure () -> String, _ condition: @escaping @MainActor () -> Bool
    ) async throws {
      do {
        try await waitForNativeFrame(condition)
      } catch {
        Issue.record(
          "Timed out at \(label()): post-expand=\(sortedControls(id: "post-expand").map { $0.currentTitle ?? "nil" }), quote-expand=\(sortedControls(id: "quote-expand").map { $0.currentTitle ?? "nil" }), carousels=\(horizontalCarousels(in: host.view).map(\.contentOffset.x))"
        )
        throw error
      }
    }

    let showMoreTitle = String(localized: "Show more")
    let showLessTitle = String(localized: "Show less")

    // Both interactive occurrences render post-expand and quote-expand (previewOnly also renders
    // post-expand because collapseLongPosts is enabled, but does not render quote-expand).
    // All three start masked, so zero horizontal media carousels are mounted.
    try await waitStage("initial collapsed & masked") {
      host.view.layoutIfNeeded()
      return sortedControls(id: "post-expand").count == 3
        && sortedControls(id: "quote-expand").count == 2
        && horizontalCarousels(in: host.view).isEmpty
    }

    // 1. Expand occurrence 1's body and quote, reveal its sensitive media, and select image 2.
    sortedControls(id: "post-expand")[0].sendActions(for: .touchUpInside)
    sortedControls(id: "quote-expand")[0].sendActions(for: .touchUpInside)
    rowState.setMediaWarningRevealed(true, for: occ1PostKey)
    rowState.setSelectedMedia(media2.id, for: occ1PostKey)

    try await waitStage("occurrence 1 expanded, revealed & scrolled to image 2") {
      host.view.layoutIfNeeded()
      let posts = sortedControls(id: "post-expand")
      let quotes = sortedControls(id: "quote-expand")
      let carousels = horizontalCarousels(in: host.view)
      return posts.count == 3 && posts[0].currentTitle == showLessTitle
        && posts[1].currentTitle == showMoreTitle && posts[2].currentTitle == showMoreTitle
        && quotes.count == 2 && quotes[0].currentTitle == showLessTitle
        && quotes[1].currentTitle == showMoreTitle
        && carousels.count == 1 && carousels[0].contentOffset.x > 50
    }

    // 2. Recreate completely new TimelinePostView / TimelineQuoteCard instances (simulating cell
    //    recycling after scrolling far off-screen) and verify occurrence 1 keeps all state while
    //    occurrence 2 and previewOnly stay unaffected.
    let oldPostExpandControl = sortedControls(id: "post-expand")[0]
    let oldQuoteExpandControl = sortedControls(id: "quote-expand")[0]
    let oldCarousel = try #require(horizontalCarousels(in: host.view).first)
    harnessState.generation += 1
    try await waitStage("recreated rows preserve occurrence 1 state") {
      host.view.layoutIfNeeded()
      let posts = sortedControls(id: "post-expand")
      let quotes = sortedControls(id: "quote-expand")
      let carousels = horizontalCarousels(in: host.view)
      return posts.count == 3 && posts[0] !== oldPostExpandControl
        && posts[0].currentTitle == showLessTitle
        && posts[1].currentTitle == showMoreTitle && posts[2].currentTitle == showMoreTitle
        && quotes.count == 2 && quotes[0] !== oldQuoteExpandControl
        && quotes[0].currentTitle == showLessTitle
        && quotes[1].currentTitle == showMoreTitle
        && carousels.count == 1 && carousels[0] !== oldCarousel
        && carousels[0].contentOffset.x > 50
    }

    // 3. Changing postLineLimit collapses body text on occurrence 1 while keeping quote and media.
    preferences.set(.postLineLimit, value: "6")
    await preferences.flush()
    try await waitStage("postLineLimit collapses body only") {
      host.view.layoutIfNeeded()
      let posts = sortedControls(id: "post-expand")
      let quotes = sortedControls(id: "quote-expand")
      let carousels = horizontalCarousels(in: host.view)
      return posts.count == 3 && posts[0].currentTitle == showMoreTitle
        && quotes.count == 2 && quotes[0].currentTitle == showLessTitle
        && carousels.count == 1
    }

    // 4. Clearing the page store resets quote expansion and sensitive media reveal.
    rowState.clear()
    try await waitStage("clear resets quote and sensitive media") {
      host.view.layoutIfNeeded()
      let quotes = sortedControls(id: "quote-expand")
      return quotes.count == 2 && quotes[0].currentTitle == showMoreTitle
        && horizontalCarousels(in: host.view).isEmpty
    }
  }
}
