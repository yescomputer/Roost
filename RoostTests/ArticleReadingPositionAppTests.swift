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

private actor ArticleTestImages: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) throws -> LoadedImage { throw ImageLoadError.unavailable }
}

private actor ArticleDetailSource: TimelineDataSource {
  private let articlePostID: String
  private let embeddedPostID: String
  private let blockCount: Int

  init(articlePostID: String, embeddedPostID: String, blockCount: Int = 24) {
    self.articlePostID = articlePostID
    self.embeddedPostID = embeddedPostID
    self.blockCount = blockCount
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    let query = ticket.binding.query
    let targetID = query.owner ?? articlePostID
    let postID = PostIdentity(postID: targetID)
    var patch = PostPatch(id: postID)
    if targetID == articlePostID {
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: "Long form article lead-in caption.", textRevision: "art-cap",
            indexUnit: .utf16)))
      let blocks: [ArticleBlock] = (0..<blockCount).map { index in
        let text =
          "Paragraph \(index): "
          + String(
            repeating:
              "Detailed article narrative sentence \(index) describing architecture and layout continuity. ",
            count: 5)
        let embedded: PostIdentity? = index == 10 ? PostIdentity(postID: embeddedPostID) : nil
        return ArticleBlock(
          id: String(index),
          kind: index == 0 || index == 10 ? .heading : .paragraph,
          text: TextDocument(rawText: text, textRevision: "art-b-\(index)", indexUnit: .utf16),
          media: [], sources: [], headingLevel: index == 0 || index == 10 ? 2 : nil,
          embeddedPost: embedded)
      }
      patch.articlePreview = .value(
        ArticlePreview(
          id: "article-continuity-1", title: "Reading Continuity Article",
          preview: "Summary preview", body: ArticleBody(blocks: blocks, cover: nil),
          readingStatus: .full, fetchedAt: Date()))
    } else {
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: "Embedded post \(targetID) opened from mid-article.",
            textRevision: "emb-\(targetID)", indexUnit: .utf16)))
    }
    var delta = EntityDelta()
    delta.posts = [patch]
    let entry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "entry-\(targetID)"), sortIndex: "100",
      content: .item(.post(.present(postID), repost: nil)))
    let batch = NormalizedBatch(
      entities: delta,
      patch: TimelinePatch(
        query: query, direction: ticket.direction, instructions: [.clear, .add([entry])]),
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

@MainActor @Observable private final class ArticleHarnessState {
  var path: [AppRoute] = []
  var containerSize = CGSize(width: 390, height: 740)
  var dynamicType: DynamicTypeSize = .large
  var blockFramesInWindow: [String: CGRect] = [:]
  var scrollViewportInWindow: CGRect = .zero
}

private struct ArticleContinuityHarnessView: View {
  let account: AccountRef
  let articlePostID: PostIdentity
  let reader: TimelineReader
  let preferences: PreferencesModel
  let positionStore: ArticleReadingPositionStore
  let model: TimelinePageModel
  let state: ArticleHarnessState

  var body: some View {
    @Bindable var bindable = state
    NavigationStack(path: $bindable.path) {
      TimelinePageView(
        query: QueryIdentity(account: account.id, timeline: .post, owner: articlePostID.postID),
        account: account, reader: reader, images: ArticleTestImages(),
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
        model: model
      )
      .navigationTitle("Post")
      .navigationBarTitleDisplayMode(.inline)
      .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) {
        state.scrollViewportInWindow = $0
      }
      .navigationDestination(for: AppRoute.self) { route in
        if case .post(let embeddedID, _) = route {
          TimelinePageView(
            query: QueryIdentity(account: account.id, timeline: .post, owner: embeddedID.postID),
            account: account, reader: reader, images: ArticleTestImages(),
            environment: MediaEnvironment(
              isExpensive: false, isConstrained: false, isLowPower: false)
          )
          .navigationTitle("Post")
          .navigationBarTitleDisplayMode(.inline)
        }
      }
    }
    .frame(width: state.containerSize.width, height: state.containerSize.height)
    .readingTypography(preferences.textSize)
    .environment(\.dynamicTypeSize, state.dynamicType)
    .environment(\.scenePhase, .active)
    .environment(\.timelinePageVisible, true)
    .environment(\.openRoute, RouteOpener { state.path.append($0) })
    .transformEnvironment(\.readingServices) {
      $0.preferences = preferences
      $0.articlePositions = positionStore
    }
  }
}

@Suite(.serialized) @MainActor struct ArticleReadingPositionAppTests {
  private let ownerA = AccountRef(id: AccountID(userID: "article-reader-a"), sessionGeneration: 1)
  private let ownerB = AccountRef(id: AccountID(userID: "article-reader-b"), sessionGeneration: 1)

  private func findScrollView(in view: UIView) -> UIScrollView? {
    if let scroll = view as? UIScrollView, scroll.bounds.height > 150 { return scroll }
    return view.subviews.lazy.compactMap(findScrollView).first
  }

  /// Measures a block's on-screen Y distance from the visible top edge of `scroll` using
  /// the live rendered block frame reported by `ArticleReadingView` in the scroll content space.
  private func blockTopOffsetFromViewport(
    _ blockID: String, store: ArticleReadingPositionStore, owner: AccountRef,
    query: QueryIdentity, scroll: UIScrollView
  ) -> CGFloat? {
    guard let frame = store.liveBlockFrame(blockID, for: owner, query: query) else { return nil }
    let normalizedScrollOffset = scroll.contentOffset.y + scroll.adjustedContentInset.top
    return frame.minY - normalizedScrollOffset
  }

  private func waitStage(
    _ label: @autoclosure () -> String, timeout: Duration = .seconds(5),
    _ condition: @escaping @MainActor () -> Bool
  ) async throws {
    do {
      try await waitForNativeFrame(timeout: timeout, condition)
    } catch {
      Issue.record("Timed out at stage: \(label())")
      throw error
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func midArticlePositionSurvivesTextSizeChangeResizeEmbeddedPostReturnAndYieldsToUserScroll()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let articlePostID = PostIdentity(postID: "article-post-1")
    let embeddedPostID = PostIdentity(postID: "embedded-post-99")
    let source = ArticleDetailSource(
      articlePostID: articlePostID.postID, embeddedPostID: embeddedPostID.postID, blockCount: 24)
    let reader = TimelineReader(store: TimelineStore(), cache: cache, source: source)
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    let positionStore = ArticleReadingPositionStore(recordsLiveFrames: true)
    let model = TimelinePageModel()
    let state = ArticleHarnessState()

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: ArticleContinuityHarnessView(
        account: ownerA, articlePostID: articlePostID, reader: reader, preferences: preferences,
        positionStore: positionStore, model: model, state: state))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }

    let articleQuery = QueryIdentity(
      account: ownerA.id, timeline: .post, owner: articlePostID.postID)
    try await waitStage("initial article layout (rows=\(model.rows.count))") {
      host.view.layoutIfNeeded()
      return !model.rows.isEmpty
        && self.findScrollView(in: host.view) != nil
        && positionStore.liveBlockFrame("10", for: self.ownerA, query: articleQuery) != nil
    }
    let scroll = try #require(findScrollView(in: host.view))

    // Scroll mid-article so article-block-10 sits cleanly near the top of the visible viewport.
    let block10InitialFrame = try #require(
      positionStore.liveBlockFrame("10", for: ownerA, query: articleQuery))
    let targetOffsetY = block10InitialFrame.minY - scroll.adjustedContentInset.top
    scroll.setContentOffset(CGPoint(x: 0, y: targetOffsetY), animated: false)
    try await waitStage("block 10 aligned near viewport top") {
      host.view.layoutIfNeeded()
      guard
        let delta = self.blockTopOffsetFromViewport(
          "10", store: positionStore, owner: self.ownerA, query: articleQuery, scroll: scroll)
      else { return false }
      return abs(delta) < 16
    }
    let baselineDelta = try #require(
      blockTopOffsetFromViewport(
        "10", store: positionStore, owner: ownerA, query: articleQuery, scroll: scroll))
    #expect(abs(baselineDelta) < 16)

    // 1. Change font size mid-article (via the same preference written by article-text-size).
    preferences.set(.textSize, value: ReadingTextSize.extraLarge.rawValue)
    try await waitStage(
      "after font size change (offset=\(scroll.contentOffset.y), target=\(targetOffsetY))"
    ) {
      host.view.layoutIfNeeded()
      guard
        let delta = self.blockTopOffsetFromViewport(
          "10", store: positionStore, owner: self.ownerA, query: articleQuery, scroll: scroll)
      else { return false }
      // Scroll offset must have grown because paragraphs 0...9 grew taller, keeping block 10 at top.
      return scroll.contentOffset.y > targetOffsetY + 40 && abs(delta) < 40
    }
    let afterFontChangeDelta = try #require(
      blockTopOffsetFromViewport(
        "10", store: positionStore, owner: ownerA, query: articleQuery, scroll: scroll))
    #expect(abs(afterFontChangeDelta) < 40)

    // 2. Rotate / resize container to landscape width and back: block 10 remains at viewport top.
    state.containerSize = CGSize(width: 680, height: 390)
    try await waitStage("after landscape resize") {
      host.view.layoutIfNeeded()
      guard
        let delta = self.blockTopOffsetFromViewport(
          "10", store: positionStore, owner: self.ownerA, query: articleQuery, scroll: scroll)
      else { return false }
      return abs(delta) < 45
    }
    let afterLandscapeDelta = try #require(
      blockTopOffsetFromViewport(
        "10", store: positionStore, owner: ownerA, query: articleQuery, scroll: scroll))
    #expect(abs(afterLandscapeDelta) < 45)

    state.containerSize = CGSize(width: 390, height: 740)
    try await waitStage("after portrait restore") {
      host.view.layoutIfNeeded()
      guard
        let delta = self.blockTopOffsetFromViewport(
          "10", store: positionStore, owner: self.ownerA, query: articleQuery, scroll: scroll)
      else { return false }
      return abs(delta) < 45
    }

    // 3. Open the embedded post from block 10, change text size while away, and return.
    state.path.append(.post(embeddedPostID))
    try await waitStage("saved anchor on embedded push") {
      host.view.layoutIfNeeded()
      return positionStore.anchor(for: self.ownerA, query: articleQuery)?.blockID == "10"
    }
    preferences.set(.textSize, value: ReadingTextSize.standard.rawValue)
    state.path.removeAll()
    try await waitStage("restored block 10 after embedded pop") {
      host.view.layoutIfNeeded()
      guard let currentScroll = self.findScrollView(in: host.view),
        let delta = self.blockTopOffsetFromViewport(
          "10", store: positionStore, owner: self.ownerA, query: articleQuery,
          scroll: currentScroll)
      else { return false }
      return abs(delta) < 45
    }

    // 3b. User-initiated scroll to another paragraph is never hijacked back to block 10.
    let scrollAfterReturn = try #require(findScrollView(in: host.view))
    let block18Frame = try #require(
      positionStore.liveBlockFrame("18", for: ownerA, query: articleQuery))
    let block18OffsetY = block18Frame.minY - scrollAfterReturn.adjustedContentInset.top
    scrollAfterReturn.setContentOffset(CGPoint(x: 0, y: block18OffsetY), animated: false)
    for _ in 0..<12 {
      try await Task.sleep(for: .milliseconds(30))
      host.view.layoutIfNeeded()
    }
    let block18Delta = try #require(
      blockTopOffsetFromViewport(
        "18", store: positionStore, owner: ownerA, query: articleQuery, scroll: scrollAfterReturn))
    #expect(abs(block18Delta) < 30)

    // 4. Verify account isolation: another account opening the exact same article starts at top.
    let modelB = TimelinePageModel()
    let stateB = ArticleHarnessState()
    let hostB = UIHostingController(
      rootView: ArticleContinuityHarnessView(
        account: ownerB, articlePostID: articlePostID, reader: reader, preferences: preferences,
        positionStore: positionStore, model: modelB, state: stateB))
    window.rootViewController = hostB
    window.makeKeyAndVisible()
    defer { modelB.stop() }
    try await waitForNativeFrame {
      hostB.view.layoutIfNeeded()
      return !modelB.rows.isEmpty && self.findScrollView(in: hostB.view) != nil
    }
    let scrollB = try #require(findScrollView(in: hostB.view))
    #expect(abs(scrollB.contentOffset.y + scrollB.adjustedContentInset.top) <= 2)
  }

  // A dismissed page must release its presentation and close its reader slot. Driving the
  // host to a different root exercises the real environment callbacks installed by SwiftUI.
  @Test(.timeLimit(.minutes(1)))
  func discardingTimelineReleasesPageAndClosesItsBinding() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let reader = TimelineReader(
      store: store, cache: try TimelineFileCache(root: root),
      source: ArticleDetailSource(articlePostID: "article", embeddedPostID: "embedded"))
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(rootView: AnyView(EmptyView()))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }

    for postID in ["ordinary", "article"] {
      weak var released: TimelinePageModel?
      do {
        let page = TimelinePageModel()
        released = page
        host.rootView = AnyView(
          TimelinePageView(
            query: QueryIdentity(account: ownerA.id, timeline: .post, owner: postID),
            account: ownerA, reader: reader, images: ArticleTestImages(),
            environment: MediaEnvironment(
              isExpensive: false, isConstrained: false, isLowPower: false),
            model: page
          )
          .environment(\.scenePhase, .active)
          .environment(\.timelinePageVisible, true))
        try await waitStage("present \(postID)") {
          host.view.layoutIfNeeded()
          return !page.rows.isEmpty && self.findScrollView(in: host.view) != nil
        }
        #expect(await store.bindingCount == 1)
        host.rootView = AnyView(EmptyView())
        host.view.layoutIfNeeded()
      }
      do {
        try await waitForNativeFrame { await store.bindingCount == 0 }
      } catch {
        let count = await store.bindingCount
        Issue.record("Dismissing \(postID) left \(count) bindings, page alive \(released != nil)")
        throw error
      }
      #expect(released == nil)
    }
  }
}
