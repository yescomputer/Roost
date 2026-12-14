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

private actor ArticleTestTranslator: PostTranslating {
  let translatedText: String
  private(set) var requests: [PostTranslationRequest] = []

  init(translatedText: String) {
    self.translatedText = translatedText
  }

  func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
    -> RoostDomain.Translation
  {
    requests.append(request)
    return RoostDomain.Translation(
      sourceRevision: request.textRevision,
      text: translatedText,
      detectedSource: "ja",
      provider: RoostDomain.Translation.xProvider)
  }
}

private actor ArticleDetailSource: TimelineDataSource {
  private let articlePostID: String
  private let embeddedPostID: String
  private let blockCount: Int
  private let captionText: String
  private let translatable: Bool
  private let mediaWarning: PostMediaWarning?
  private let includeMedia: Bool

  init(
    articlePostID: String,
    embeddedPostID: String,
    blockCount: Int = 24,
    captionText: String = "Long form article lead-in caption.",
    translatable: Bool = false,
    mediaWarning: PostMediaWarning? = nil,
    includeMedia: Bool = false
  ) {
    self.articlePostID = articlePostID
    self.embeddedPostID = embeddedPostID
    self.blockCount = blockCount
    self.captionText = captionText
    self.translatable = translatable
    self.mediaWarning = mediaWarning
    self.includeMedia = includeMedia
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    let query = ticket.binding.query
    let targetID = query.owner ?? articlePostID
    let authorID = UserIdentity(userID: "article-author")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Article Author")
    author.username = .value("article_author")
    let postID = PostIdentity(postID: targetID)
    var patch = PostPatch(id: postID)
    patch.author = .value(authorID)
    if targetID == articlePostID {
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: captionText, textRevision: "art-cap",
            indexUnit: .utf16)))
      if translatable {
        patch.translatable = .value(true)
      }
      if let mediaWarning {
        patch.mediaWarning = .value(mediaWarning)
      }
      if includeMedia {
        let photo = Media(
          id: .remote("post-photo-1"), kind: .image,
          previewURL: URL(string: "https://pbs.twimg.com/media/SYNTHETIC.jpg"),
          alt: "Post attachment", width: 600, height: 400, durationMilliseconds: nil, variants: [])
        patch.media = .value([photo])
      }
      let blocks: [ArticleBlock] = (0..<blockCount).map { index in
        let text =
          "Paragraph \(index): "
          + String(
            repeating:
              "Detailed article narrative sentence \(index) describing architecture and layout continuity. ",
            count: 5)
        let embedded: PostIdentity? = index == 10 ? PostIdentity(postID: embeddedPostID) : nil
        let isHeading = index == 0 || index == 9 || index == 18
        return ArticleBlock(
          id: String(index),
          kind: isHeading ? .heading : .paragraph,
          text: TextDocument(rawText: text, textRevision: "art-b-\(index)", indexUnit: .utf16),
          media: [], sources: [], headingLevel: isHeading ? 2 : nil,
          embeddedPost: embedded)
      }
      let coverMedia: Media? =
        includeMedia
        ? Media(
          id: .remote("article-cover-1"), kind: .image,
          previewURL: URL(string: "https://pbs.twimg.com/media/SYNTHETIC-COVER.jpg"),
          alt: "Article cover", width: 600, height: 400, durationMilliseconds: nil, variants: [])
        : nil
      patch.articlePreview = .value(
        ArticlePreview(
          id: "article-continuity-1", title: "Reading Continuity Article",
          preview: "Summary preview", body: ArticleBody(blocks: blocks, cover: coverMedia),
          readingStatus: .full, fetchedAt: Date()))
    } else {
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: "Embedded post \(targetID) opened from mid-article.",
            textRevision: "emb-\(targetID)", indexUnit: .utf16)))
    }
    var delta = EntityDelta()
    delta.users = [author]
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

private actor SuspendedArticleThreadSource: TimelineDataSource {
  private let focalID: PostIdentity
  private let article: ArticlePreview
  private var continuation: CheckedContinuation<Void, Never>?
  private var released = false

  init(focalID: PostIdentity, article: ArticlePreview) {
    self.focalID = focalID
    self.article = article
  }

  func release() {
    released = true
    continuation?.resume()
    continuation = nil
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    if !released {
      await withCheckedContinuation { continuation = $0 }
    }
    let query = ticket.binding.query
    let authorID = UserIdentity(userID: "article-author")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Article Author")
    author.username = .value("article_author")

    var entries: [TimelineEntry] = []
    var posts: [PostPatch] = []
    for idx in 1...2 {
      let ancID = PostIdentity(postID: "anc-\(idx)")
      var patch = PostPatch(id: ancID)
      patch.author = .value(authorID)
      patch.content = .value(
        .plain(
          TextDocument(
            rawText:
              "Ancestor \(idx): "
              + String(repeating: "Thread lead-in context before the article. ", count: 4),
            textRevision: "anc-\(idx)", indexUnit: .utf16)))
      posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "entry-anc-\(idx)"),
          sortIndex: String(300 - idx * 10),
          content: .item(.post(.present(ancID), repost: nil))))
    }

    var focalPatch = PostPatch(id: focalID)
    focalPatch.author = .value(authorID)
    focalPatch.content = .value(
      .plain(
        TextDocument(
          rawText: "Preheated article focal caption.", textRevision: "focal-cap",
          indexUnit: .utf16)))
    focalPatch.articlePreview = .value(article)
    posts.append(focalPatch)
    entries.append(
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "entry-focal-formal"),
        sortIndex: "200",
        content: .item(.post(.present(focalID), repost: nil))))

    for idx in 1...2 {
      let repID = PostIdentity(postID: "reply-\(idx)")
      var patch = PostPatch(id: repID)
      patch.author = .value(authorID)
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: "Reply \(idx) under the split article.",
            textRevision: "rep-\(idx)", indexUnit: .utf16)))
      posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "entry-reply-\(idx)"),
          sortIndex: String(100 - idx * 10),
          content: .item(.post(.present(repID), repost: nil))))
    }

    var delta = EntityDelta()
    delta.users = [author]
    delta.posts = posts
    let batch = NormalizedBatch(
      entities: delta,
      patch: TimelinePatch(
        query: query, direction: ticket.direction, instructions: [.clear, .add(entries)]),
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

@MainActor
private final class ArticleFrameAnchorSampler: NSObject {
  private var displayLink: CADisplayLink?
  private let measureDrift: @MainActor () -> CGFloat?
  private(set) var drifts: [CGFloat] = []

  init(measureDrift: @escaping @MainActor () -> CGFloat?) {
    self.measureDrift = measureDrift
    super.init()
  }

  func recordNow() {
    if let drift = measureDrift(), drift.isFinite {
      drifts.append(drift)
    }
  }

  func start() {
    stop()
    let link = CADisplayLink(target: self, selector: #selector(onTick))
    displayLink = link
    link.add(to: .main, forMode: .common)
  }

  @objc private func onTick() { recordNow() }

  func stop() {
    displayLink?.invalidate()
    displayLink = nil
  }

  var maxDrift: CGFloat { drifts.max() ?? .nan }
  var finalDrift: CGFloat { drifts.last ?? .nan }
}

@MainActor @Observable private final class ArticleHarnessState {
  var path: [AppRoute] = []
  var containerSize = CGSize(width: 390, height: 740)
  var dynamicType: DynamicTypeSize = .large
}

private struct ArticleContinuityHarnessView: View {
  let account: AccountRef
  let articlePostID: PostIdentity
  let reader: TimelineReader
  let preferences: PreferencesModel
  let positionStore: ArticleReadingPositionStore
  let model: TimelinePageModel
  let state: ArticleHarnessState
  var translator: (any PostTranslating)? = nil
  var focalTranslation: FocalPostTranslation? = nil
  var preheatCoordinator: PostDetailPreheatCoordinator? = nil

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
    .transformEnvironment(\.readingDisplay) {
      $0.lineHeight = preferences.lineHeight
    }
    .environment(\.dynamicTypeSize, state.dynamicType)
    .environment(\.scenePhase, .active)
    .environment(\.timelinePageVisible, true)
    .environment(\.openRoute, RouteOpener { state.path.append($0) })
    .transformEnvironment(\.readingServices) {
      $0.preferences = preferences
      $0.articlePositions = positionStore
      $0.postTranslator = translator
      $0.postDetailPreheat = preheatCoordinator
    }
    .transformEnvironment(\.postContext) {
      $0.focalPostTranslation = focalTranslation
    }
    .task(id: focalTranslation?.model.attempt) {
      if let focalTranslation {
        await focalTranslation.model.run(using: translator)
      }
    }
  }
}

@Suite(.serialized) @MainActor struct ArticleReadingPositionAppTests {
  private let ownerA = AccountRef(id: AccountID(userID: "article-reader-a"), sessionGeneration: 1)
  private let ownerB = AccountRef(id: AccountID(userID: "article-reader-b"), sessionGeneration: 1)

  private func findCollectionView(in view: UIView) -> UICollectionView? {
    if let cv = view as? UICollectionView, cv.accessibilityIdentifier == "timeline-page" {
      return cv
    }
    return view.subviews.lazy.compactMap(findCollectionView).first
  }

  private func findControls(in view: UIView, id: String) -> [BoundedPostControl] {
    var result: [BoundedPostControl] = []
    if let control = view as? BoundedPostControl, control.accessibilityIdentifier == id {
      result.append(control)
    }
    for sub in view.subviews {
      result.append(contentsOf: findControls(in: sub, id: id))
    }
    return result
  }

  private func findAccessibilityElement(withID id: String, in view: UIView) -> NSObject? {
    if view.accessibilityIdentifier == id { return view }
    if let elements = view.accessibilityElements {
      for element in elements {
        if let found = findAccessibilityElement(withID: id, inElement: element) {
          return found
        }
      }
    }
    for sub in view.subviews {
      if let found = findAccessibilityElement(withID: id, in: sub) { return found }
    }
    return nil
  }

  private func findAccessibilityElement(withID id: String, inElement element: Any) -> NSObject? {
    if let identifiable = element as? any UIAccessibilityIdentification,
      identifiable.accessibilityIdentifier == id,
      let object = element as? NSObject
    {
      return object
    }
    if let view = element as? UIView {
      return findAccessibilityElement(withID: id, in: view)
    }
    if let object = element as? NSObject, let children = object.accessibilityElements {
      for child in children {
        if let found = findAccessibilityElement(withID: id, inElement: child) { return found }
      }
    }
    return nil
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

  /// Measures absolute drift (in points) between a paragraph's fractional anchor point
  /// (`frame.minY + fraction * frame.height`) and the visible viewport top (`contentOffset.y + topInset`).
  private func paragraphFractionalDrift(
    _ itemID: TimelineListItemID,
    fraction: CGFloat,
    controller: TimelineCollectionViewController
  ) -> CGFloat? {
    guard let frame = controller.layout.frame(for: itemID), frame.height > 0 else { return nil }
    let cv = controller.collectionView
    let visibleTop = cv.contentOffset.y + cv.adjustedContentInset.top
    let expectedVisibleTop = frame.minY + fraction * frame.height
    return abs(expectedVisibleTop - visibleTop)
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
    let articleID = "article-continuity-1"
    let source = ArticleDetailSource(
      articlePostID: articlePostID.postID, embeddedPostID: embeddedPostID.postID, blockCount: 24)
    let reader = TimelineReader(store: TimelineStore(), cache: cache, source: source)
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    let positionStore = ArticleReadingPositionStore()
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
    let focalRow = TimelineRowRenderingIdentity.focal(articleQuery, ownerA)
    let headerID = TimelineListItemID.row(focalRow)
    let block10ID = TimelineListItemID.articleBlock(
      row: focalRow, articleID: articleID, blockID: "10")
    let block18ID = TimelineListItemID.articleBlock(
      row: focalRow, articleID: articleID, blockID: "18")
    let tailID = TimelineListItemID.articleTail(row: focalRow, articleID: articleID)

    try await waitStage("initial split article layout (rows=\(model.rows.count))") {
      host.view.layoutIfNeeded()
      guard let cv = self.findCollectionView(in: host.view),
        let controller = cv.delegate as? TimelineCollectionViewController
      else { return false }
      return !model.rows.isEmpty
        && controller.appliedItems.count >= 26
        && controller.layout.frame(for: block10ID) != nil
    }
    let cv = try #require(findCollectionView(in: host.view))
    let controller = try #require(cv.delegate as? TimelineCollectionViewController)

    // 0. Verify split structure & exact ordering: header -> blocks 0...23 -> tail.
    let expectedSplitItems: [TimelineListItemID] =
      [headerID]
      + (0..<24).map { .articleBlock(row: focalRow, articleID: articleID, blockID: String($0)) }
      + [tailID]
    #expect(Array(controller.appliedItems.prefix(expectedSplitItems.count)) == expectedSplitItems)

    // Scroll mid-article so we are 35% through block 10 (testing both paragraph identity AND
    // relative intra-paragraph position across typography, line-height, and size changes).
    let targetFraction: CGFloat = 0.35
    controller.performSynchronousFarRestore(
      anchor: TimelineVisualAnchor(itemID: block10ID, intraRowOffset: 0), useFraction: false)
    cv.layoutIfNeeded()
    let block10InitialFrame = try #require(controller.layout.frame(for: block10ID))
    let initialIntra = block10InitialFrame.height * targetFraction
    let targetOffsetY = block10InitialFrame.minY + initialIntra - cv.adjustedContentInset.top
    cv.setContentOffset(CGPoint(x: 0, y: targetOffsetY), animated: false)
    cv.layoutIfNeeded()
    controller.recordStableVisualAnchorIfReady()

    let baselineDrift = try #require(
      paragraphFractionalDrift(block10ID, fraction: targetFraction, controller: controller))
    #expect(baselineDrift < 2.0)

    // Verify model ViewportAnchor maps paragraph position to an equivalent focal-header offset.
    let headerFrame = try #require(controller.layout.frame(for: headerID))
    let liveModelAnchor = try #require(model.currentViewport)
    #expect(liveModelAnchor.entryID == "entry-\(articlePostID.postID)")
    let expectedEquivalentOffset = (block10InitialFrame.minY - headerFrame.minY) + initialIntra
    #expect(abs(liveModelAnchor.offset - Double(expectedEquivalentOffset)) < 2.0)

    // 1. Change font size mid-article (standard -> extraLarge) with per-frame drift sampling.
    let fontSampler = ArticleFrameAnchorSampler { [weak controller] in
      guard let controller else { return nil }
      return self.paragraphFractionalDrift(
        block10ID, fraction: targetFraction, controller: controller)
    }
    fontSampler.start()
    fontSampler.recordNow()
    preferences.set(.textSize, value: ReadingTextSize.extraLarge.rawValue)
    try await waitStage("after font size change") {
      host.view.layoutIfNeeded()
      guard let frame = controller.layout.frame(for: block10ID),
        frame.height > block10InitialFrame.height + 10,
        let drift = self.paragraphFractionalDrift(
          block10ID, fraction: targetFraction, controller: controller)
      else { return false }
      return drift < 4.0
    }
    for _ in 0..<4 {
      try await nextNativeFrame()
      host.view.layoutIfNeeded()
    }
    fontSampler.recordNow()
    fontSampler.stop()
    let afterFontFrame = try #require(controller.layout.frame(for: block10ID))
    print(
      "[ArticleDrift] fontSize max=\((fontSampler.maxDrift * 100).rounded() / 100)pt "
        + "final=\((fontSampler.finalDrift * 100).rounded() / 100)pt "
        + "samples=\(fontSampler.drifts.count)")
    #expect(afterFontFrame.height > block10InitialFrame.height + 10)
    #expect(fontSampler.maxDrift < 20.0)
    #expect(fontSampler.finalDrift < 4.0)

    // 2. Change line height mid-article (standard -> relaxed) with per-frame drift sampling.
    let lineSampler = ArticleFrameAnchorSampler { [weak controller] in
      guard let controller else { return nil }
      return self.paragraphFractionalDrift(
        block10ID, fraction: targetFraction, controller: controller)
    }
    lineSampler.start()
    lineSampler.recordNow()
    preferences.set(.lineHeight, value: ReadingLineHeight.relaxed.rawValue)
    try await waitStage("after line height change") {
      host.view.layoutIfNeeded()
      guard let frame = controller.layout.frame(for: block10ID),
        frame.height > afterFontFrame.height + 4,
        let drift = self.paragraphFractionalDrift(
          block10ID, fraction: targetFraction, controller: controller)
      else { return false }
      return drift < 4.0
    }
    for _ in 0..<4 {
      try await nextNativeFrame()
      host.view.layoutIfNeeded()
    }
    lineSampler.recordNow()
    lineSampler.stop()
    print(
      "[ArticleDrift] lineHeight max=\((lineSampler.maxDrift * 100).rounded() / 100)pt "
        + "final=\((lineSampler.finalDrift * 100).rounded() / 100)pt "
        + "samples=\(lineSampler.drifts.count)")
    #expect(lineSampler.maxDrift < 20.0)
    #expect(lineSampler.finalDrift < 4.0)

    // 3. Resize / rotate container to landscape and back to portrait with per-frame sampling.
    let resizeSampler = ArticleFrameAnchorSampler { [weak controller] in
      guard let controller else { return nil }
      return self.paragraphFractionalDrift(
        block10ID, fraction: targetFraction, controller: controller)
    }
    resizeSampler.start()
    resizeSampler.recordNow()
    state.containerSize = CGSize(width: 680, height: 390)
    try await waitStage("after landscape resize") {
      host.view.layoutIfNeeded()
      guard abs(cv.bounds.width - 680) < 2,
        let drift = self.paragraphFractionalDrift(
          block10ID, fraction: targetFraction, controller: controller)
      else { return false }
      return drift < 6.0
    }
    for _ in 0..<4 {
      try await nextNativeFrame()
      host.view.layoutIfNeeded()
    }
    let afterLandscapeDrift = try #require(
      paragraphFractionalDrift(block10ID, fraction: targetFraction, controller: controller))
    #expect(afterLandscapeDrift < 6.0)

    state.containerSize = CGSize(width: 390, height: 740)
    try await waitStage("after portrait restore") {
      host.view.layoutIfNeeded()
      guard abs(cv.bounds.width - 390) < 2,
        let drift = self.paragraphFractionalDrift(
          block10ID, fraction: targetFraction, controller: controller)
      else { return false }
      return drift < 6.0
    }
    for _ in 0..<4 {
      try await nextNativeFrame()
      host.view.layoutIfNeeded()
    }
    resizeSampler.recordNow()
    resizeSampler.stop()
    print(
      "[ArticleDrift] resize max=\((resizeSampler.maxDrift * 100).rounded() / 100)pt "
        + "final=\((resizeSampler.finalDrift * 100).rounded() / 100)pt "
        + "samples=\(resizeSampler.drifts.count)")
    #expect(resizeSampler.maxDrift < 25.0)
    #expect(resizeSampler.finalDrift < 6.0)

    // 4. Outline jumps land at the exact top of the target heading and "Article beginning".
    let scope = ArticleScrollScope(
      owner: ownerA, post: articlePostID,
      entry: EntryIdentity(query: articleQuery, entryID: "entry-\(articlePostID.postID)"),
      child: nil)
    controller.scrollToArticleAnchor(
      ArticleScrollAnchor(scope: scope, target: .block(article: articleID, block: "18")),
      animated: false)
    host.view.layoutIfNeeded()
    let heading18Drift = try #require(
      paragraphFractionalDrift(block18ID, fraction: 0, controller: controller))
    #expect(heading18Drift < 2.0)

    controller.scrollToArticleAnchor(
      ArticleScrollAnchor(scope: scope, target: .beginning(article: articleID)),
      animated: false)
    host.view.layoutIfNeeded()
    let beginningDrift = try #require(
      paragraphFractionalDrift(headerID, fraction: 0, controller: controller))
    #expect(beginningDrift < 2.0)

    // Return to block 10 at 35% before pushing the embedded post.
    controller.performSynchronousFarRestore(
      anchor: TimelineVisualAnchor(
        itemID: block10ID, intraRowOffset: 0, intraRowFraction: targetFraction),
      useFraction: true)
    host.view.layoutIfNeeded()
    controller.recordStableVisualAnchorIfReady()
    let beforePushDrift = try #require(
      paragraphFractionalDrift(block10ID, fraction: targetFraction, controller: controller))
    #expect(beforePushDrift < 2.0)

    // 5a. Open embedded post, change text size while away, and pop back (retained controller).
    state.path.append(.post(embeddedPostID))
    try await waitStage("saved anchor on embedded push") {
      host.view.layoutIfNeeded()
      return positionStore.anchor(for: self.ownerA, query: articleQuery)?.blockID == "10"
    }
    let savedBeforePop = try #require(positionStore.anchor(for: ownerA, query: articleQuery))
    #expect(savedBeforePop.articleID == articleID)
    #expect(abs(savedBeforePop.fractionInBlock - targetFraction) < 0.05)

    preferences.set(.textSize, value: ReadingTextSize.standard.rawValue)
    preferences.set(.lineHeight, value: ReadingLineHeight.standard.rawValue)
    state.path.removeAll()
    try await waitStage("restored block 10 after embedded pop") {
      host.view.layoutIfNeeded()
      guard let currentCV = self.findCollectionView(in: host.view),
        let currentController = currentCV.delegate as? TimelineCollectionViewController,
        let drift = self.paragraphFractionalDrift(
          block10ID, fraction: targetFraction, controller: currentController)
      else { return false }
      return drift < 6.0
    }

    // 5b. Full page recreation (simulating system reclamation during embedded-post navigation):
    // a brand-new TimelinePageView + TimelinePageModel sharing `positionStore` restores block 10.
    let recreatedModel = TimelinePageModel()
    let recreatedState = ArticleHarnessState()
    let recreatedHost = UIHostingController(
      rootView: ArticleContinuityHarnessView(
        account: ownerA, articlePostID: articlePostID, reader: reader, preferences: preferences,
        positionStore: positionStore, model: recreatedModel, state: recreatedState))
    window.rootViewController = recreatedHost
    window.makeKeyAndVisible()
    defer { recreatedModel.stop() }
    try await waitStage("recreated detail page restores block 10") {
      recreatedHost.view.layoutIfNeeded()
      guard let recreatedCV = self.findCollectionView(in: recreatedHost.view),
        let recreatedController = recreatedCV.delegate as? TimelineCollectionViewController,
        let drift = self.paragraphFractionalDrift(
          block10ID, fraction: targetFraction, controller: recreatedController)
      else { return false }
      return drift < 6.0
    }
    let recreatedCV = try #require(findCollectionView(in: recreatedHost.view))
    let recreatedController = try #require(
      recreatedCV.delegate as? TimelineCollectionViewController)

    // 6. User-initiated scroll to block 18 is never hijacked back to block 10.
    recreatedController.scrollViewWillBeginDragging(recreatedCV)
    let block18Frame = try #require(recreatedController.layout.frame(for: block18ID))
    let block18OffsetY = block18Frame.minY - recreatedCV.adjustedContentInset.top
    recreatedCV.setContentOffset(CGPoint(x: 0, y: block18OffsetY), animated: false)
    recreatedController.scrollViewDidEndDragging(recreatedCV, willDecelerate: false)
    for _ in 0..<10 {
      try await nextNativeFrame()
      recreatedHost.view.layoutIfNeeded()
    }
    let afterUserScrollAnchor = try #require(recreatedController.captureCurrentVisualAnchor())
    #expect(afterUserScrollAnchor.itemID == block18ID)
    let block18Drift = try #require(
      paragraphFractionalDrift(block18ID, fraction: 0, controller: recreatedController))
    #expect(block18Drift < 2.0)

    // 7. Account isolation: another account opening the exact same article starts at top.
    let modelB = TimelinePageModel()
    let stateB = ArticleHarnessState()
    let hostB = UIHostingController(
      rootView: ArticleContinuityHarnessView(
        account: ownerB, articlePostID: articlePostID, reader: reader, preferences: preferences,
        positionStore: positionStore, model: modelB, state: stateB))
    window.rootViewController = hostB
    window.makeKeyAndVisible()
    defer { modelB.stop() }
    try await waitStage("account B initial layout") {
      hostB.view.layoutIfNeeded()
      return !modelB.rows.isEmpty && self.findCollectionView(in: hostB.view) != nil
    }
    let cvB = try #require(findCollectionView(in: hostB.view))
    #expect(abs(cvB.contentOffset.y + cvB.adjustedContentInset.top) <= 2.0)
    let queryB = QueryIdentity(account: ownerB.id, timeline: .post, owner: articlePostID.postID)
    #expect(positionStore.anchor(for: ownerB, query: queryB) == nil)
  }

  @Test(.timeLimit(.minutes(1)))
  func splitArticleHeaderAndTailSynchronizeTranslationAndSensitiveMediaState() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let articlePostID = PostIdentity(postID: "article-sync-1")
    let translatedCaption = "Translated article lead-in caption."
    let translator = ArticleTestTranslator(translatedText: translatedCaption)
    let source = ArticleDetailSource(
      articlePostID: articlePostID.postID,
      embeddedPostID: "embedded-unused",
      blockCount: 2,
      captionText: "長文記事の導入テキスト",
      translatable: true,
      mediaWarning: PostMediaWarning(title: "Sensitive content", text: "Tap to view"),
      includeMedia: true)
    let reader = TimelineReader(store: TimelineStore(), cache: cache, source: source)
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    preferences.set(.automaticTranslation, value: "off")
    await preferences.flush()
    let positionStore = ArticleReadingPositionStore()
    let model = TimelinePageModel()
    let state = ArticleHarnessState()
    let focalTranslationModel = PostTranslationModel()
    let focalTranslation = FocalPostTranslation(
      owner: ownerA, post: articlePostID, model: focalTranslationModel)

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: ArticleContinuityHarnessView(
        account: ownerA, articlePostID: articlePostID, reader: reader, preferences: preferences,
        positionStore: positionStore, model: model, state: state,
        translator: translator, focalTranslation: focalTranslation
      ))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }

    let query = QueryIdentity(account: ownerA.id, timeline: .post, owner: articlePostID.postID)
    let focalRow = TimelineRowRenderingIdentity.focal(query, ownerA)
    let tailID = TimelineListItemID.articleTail(row: focalRow, articleID: "article-continuity-1")

    try await waitStage("split sync article layout") {
      host.view.layoutIfNeeded()
      guard let cv = self.findCollectionView(in: host.view),
        let controller = cv.delegate as? TimelineCollectionViewController
      else { return false }
      return controller.appliedItems.contains(tailID)
        && !self.findControls(in: host.view, id: "translate").isEmpty
    }

    // Initially, neither header nor tail has a copyable translation, and media warning is masked.
    #expect(findControls(in: host.view, id: "post-translation-copy").isEmpty)
    let focalPost = try #require(
      model.rows.first?.children.compactMap { child -> PostRowModel? in
        if case .post(let post) = child.content { return post }
        return nil
      }.first)
    let initialTailSnapshot = PostTranslationSnapshot.resolve(
      post: focalPost, expanded: true, previewOnly: false,
      focalTranslation: focalTranslation, preferences: preferences,
      translationSettings: nil, translation: focalTranslationModel)
    #expect(initialTailSnapshot.copyableFocalTranslation == nil)

    // 1. Trigger translation from the header cell's translate button.
    let translateButton = try #require(findControls(in: host.view, id: "translate").first)
    translateButton.sendActions(for: .touchUpInside)
    try await waitStage("header translation completes and synchronizes") {
      host.view.layoutIfNeeded()
      return self.findControls(in: host.view, id: "post-translation-copy").count == 1
        && focalTranslationModel.state.visibleTranslation(for: focalPost.textRevision)?.text
          == translatedCaption
    }
    // Tail cell's resolved translation snapshot (used by tail's menu / copy translation action)
    // immediately reflects the exact same copyable translation from the shared model.
    let syncedTailSnapshot = PostTranslationSnapshot.resolve(
      post: focalPost, expanded: true, previewOnly: false,
      focalTranslation: focalTranslation, preferences: preferences,
      translationSettings: nil, translation: focalTranslationModel)
    #expect(syncedTailSnapshot.copyableFocalTranslation == translatedCaption)

    // 2. Reveal sensitive media on the shared focal TimelineRowStateStore key (the exact action
    // performed by PostMediaWarningMask in the tail cell) and verify BOTH header (cover image)
    // and tail (post attachment replacing the warning mask) update and self-size together.
    let cv = try #require(findCollectionView(in: host.view))
    let controller = try #require(cv.delegate as? TimelineCollectionViewController)
    let headerID = TimelineListItemID.row(focalRow)
    let headerHeightBeforeReveal = try #require(controller.layout.frame(for: headerID)?.height)
    controller.performSynchronousFarRestore(
      anchor: TimelineVisualAnchor(itemID: tailID, intraRowOffset: 0), useFraction: false)
    host.view.layoutIfNeeded()
    let tailHeightBeforeReveal = try #require(controller.layout.frame(for: tailID)?.height)

    let stateKey = TimelineRowStateKey.focal(
      query: query, account: ownerA, placement: .post(articlePostID))
    #expect(!model.rowState.isMediaWarningRevealed(for: stateKey))
    model.rowState.setMediaWarningRevealed(true, for: stateKey)
    try await waitStage("tail reveals media and grows in place") {
      host.view.layoutIfNeeded()
      guard let tailHeight = controller.layout.frame(for: tailID)?.height else { return false }
      return model.rowState.isMediaWarningRevealed(for: stateKey)
        && tailHeight > tailHeightBeforeReveal + 20
    }
    // Scroll back to header: cover media is now unmasked from the exact same shared state,
    // growing the header cell height significantly.
    controller.performSynchronousFarRestore(
      anchor: TimelineVisualAnchor(itemID: headerID, intraRowOffset: 0), useFraction: false)
    try await waitStage("header reveals cover media from shared state") {
      host.view.layoutIfNeeded()
      guard let headerHeight = controller.layout.frame(for: headerID)?.height else { return false }
      return headerHeight > headerHeightBeforeReveal + 100
    }
    // Toggling back to original in header also clears tail's copyable translation.
    let showOriginalButton = try #require(findControls(in: host.view, id: "translate").first)
    showOriginalButton.sendActions(for: .touchUpInside)
    try await waitStage("header return to original syncs tail snapshot") {
      host.view.layoutIfNeeded()
      return self.findControls(in: host.view, id: "post-translation-copy").isEmpty
    }
    let clearedTailSnapshot = PostTranslationSnapshot.resolve(
      post: focalPost, expanded: true, previewOnly: false,
      focalTranslation: focalTranslation, preferences: preferences,
      translationSettings: nil, translation: focalTranslationModel)
    #expect(clearedTailSnapshot.copyableFocalTranslation == nil)
  }

  @Test(.timeLimit(.minutes(1)))
  func preheatedArticleFocalToFormalRowWithAncestorsKeepsParagraphIdentitiesAndPosition()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let focalID = PostIdentity(postID: "preheated-art-1")
    let articleID = "preheated-article-id"
    let blocks: [ArticleBlock] = (0..<16).map { index in
      ArticleBlock(
        id: String(index),
        kind: index == 0 ? .heading : .paragraph,
        text: TextDocument(
          rawText:
            "Preheated paragraph \(index): "
            + String(repeating: "Continuity across preheated to formal switch. ", count: 5),
          textRevision: "pre-b-\(index)", indexUnit: .utf16),
        media: [], sources: [], headingLevel: index == 0 ? 2 : nil)
    }
    let article = ArticlePreview(
      id: articleID, title: "Preheated Long Article", preview: "Summary",
      body: ArticleBody(blocks: blocks, cover: nil), readingStatus: .full, fetchedAt: Date())
    let preheatedPost = PostRowModel(
      id: focalID, owner: ownerA, revision: 1,
      author: UserRowModel(
        id: UserIdentity(userID: "article-author"), name: "Article Author",
        username: "article_author", avatar: nil, bio: nil, followers: nil, following: nil,
        available: true),
      text: AttributedString("Preheated article focal caption."), createdAt: Date(),
      counts: [:], media: [], quote: nil, repostedBy: nil, article: article, available: true)

    let preheat = PostDetailPreheatCoordinator()
    preheat.preheat(
      preheatedPost, images: ArticleTestImages(),
      environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
      preference: .auto, mediaAllowed: true, availableWidth: 350, scale: 3)

    let source = SuspendedArticleThreadSource(focalID: focalID, article: article)
    let reader = TimelineReader(store: TimelineStore(), cache: cache, source: source)
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    let positionStore = ArticleReadingPositionStore()
    let model = TimelinePageModel()
    let state = ArticleHarnessState()

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: ArticleContinuityHarnessView(
        account: ownerA, articlePostID: focalID, reader: reader, preferences: preferences,
        positionStore: positionStore, model: model, state: state, preheatCoordinator: preheat))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      model.stop()
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }

    let query = QueryIdentity(account: ownerA.id, timeline: .post, owner: focalID.postID)
    let focalRow = TimelineRowRenderingIdentity.focal(query, ownerA)
    let headerID = TimelineListItemID.row(focalRow)
    let block8ID = TimelineListItemID.articleBlock(
      row: focalRow, articleID: articleID, blockID: "8")
    let tailID = TimelineListItemID.articleTail(row: focalRow, articleID: articleID)

    // 1. Preheated focal Article is already split into header + 16 blocks + tail before network returns.
    try await waitStage("preheated split article rendered") {
      host.view.layoutIfNeeded()
      guard let cv = self.findCollectionView(in: host.view),
        let controller = cv.delegate as? TimelineCollectionViewController
      else { return false }
      return model.rows.isEmpty
        && controller.appliedItems.contains(headerID)
        && controller.appliedItems.contains(block8ID)
        && controller.appliedItems.contains(tailID)
    }
    let cv = try #require(findCollectionView(in: host.view))
    let controller = try #require(cv.delegate as? TimelineCollectionViewController)
    let preheatedBlockIDs = controller.appliedItems.filter {
      if case .articleBlock = $0 { return true }
      return false
    }
    #expect(preheatedBlockIDs.count == 16)

    // 2. Scroll mid-article to block 8 (20 pt into block 8) while still on preheated display.
    controller.performSynchronousFarRestore(
      anchor: TimelineVisualAnchor(itemID: block8ID, intraRowOffset: 20), useFraction: false)
    host.view.layoutIfNeeded()
    let beforeFrame = try #require(controller.layout.frame(for: block8ID))
    let expectedRelativeTop = beforeFrame.minY - (cv.contentOffset.y + cv.adjustedContentInset.top)
    #expect(abs(expectedRelativeTop - (-20)) < 2.0)

    // 3. Release formal thread response with 2 ancestors above + formal focal + 2 replies below.
    let sampler = ArticleFrameAnchorSampler { [weak controller] in
      guard let controller, let frame = controller.layout.frame(for: block8ID) else { return nil }
      let visibleTop =
        controller.collectionView.contentOffset.y
        + controller.collectionView.adjustedContentInset.top
      return abs((frame.minY - visibleTop) - expectedRelativeTop)
    }
    sampler.start()
    sampler.recordNow()
    await source.release()
    try await waitStage("formal thread rows with ancestors installed") {
      host.view.layoutIfNeeded()
      return model.rows.count == 5
        && (controller.layout.frame(for: headerID)?.minY ?? 0) > 100
    }
    for _ in 0..<5 {
      try await nextNativeFrame()
      host.view.layoutIfNeeded()
    }
    sampler.recordNow()
    sampler.stop()

    // Paragraph item IDs are identical across the preheated -> formal switch.
    let formalBlockIDs = controller.appliedItems.filter {
      if case .articleBlock = $0 { return true }
      return false
    }
    #expect(formalBlockIDs == preheatedBlockIDs)
    // Ancestors inserted above shifted headerFrame.minY down, while block 8 stayed pinned on screen.
    let formalHeaderFrame = try #require(controller.layout.frame(for: headerID))
    #expect(formalHeaderFrame.minY > 100)
    #expect(sampler.maxDrift < 2.0)
    #expect(sampler.finalDrift < 2.0)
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
          return !page.rows.isEmpty && self.findCollectionView(in: host.view) != nil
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
