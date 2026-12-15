import Foundation
import Observation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostPlatform
import RoostText
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

private actor BodyTestImages: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) throws -> LoadedImage { throw ImageLoadError.unavailable }
}

private actor BodyTestSource: TimelineDataSource {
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
        instructions: [.clear, .add(entries), .terminate(.append)]),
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

@MainActor @Suite(.serialized) struct PostTextLayoutAppTests {
  private let owner = AccountRef(id: AccountID(userID: "textkit-reader"), sessionGeneration: 1)

  private func makeWindow(rootViewController: UIViewController) throws -> (UIWindow, UIWindow?) {
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 430, height: 932)
    window.rootViewController = rootViewController
    window.makeKeyAndVisible()
    return (window, previous)
  }

  private func tearDown(_ window: UIWindow, restoring previous: UIWindow?) {
    window.isHidden = true
    window.rootViewController = nil
    previous?.makeKey()
  }

  private func findAll<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
    let own = (view as? T).map { [$0] } ?? []
    return own + view.subviews.flatMap { findAll(type, in: $0) }
  }

  /// Verifies 5 text sizes × 3 line heights height parity between TextKit (`PostTextLayout`)
  /// and SwiftUI `Text` on the exact same text and column width (Latin, CJK, and RTL).
  @Test(.timeLimit(.minutes(1)))
  func fiveTextSizesByThreeLineHeightsMatchSwiftUITextHeights() async throws {
    let columnWidth: CGFloat = 330
    let samples: [(name: String, text: String, cjk: Bool, rtl: Bool)] = [
      (
        "Latin",
        "A steady reading rhythm makes long posts comfortable to scan without crowding lines together across every size setting.",
        false, false
      ),
      (
        "CJK",
        "一段用于核对五档字号与三档行距的中文正文，确保更换为 TextKit 排版后行高与整段高度与原实现保持一致，不出现明显偏移。",
        true, false
      ),
      (
        "RTL",
        "نص عربي تجريبي للتحقق من محاذاة الفقرات وارتفاع السطور عبر جميع أحجام الخطوط وتباعد الأسطر في القراءة.",
        false, true
      ),
    ]

    let cache = PostTextLayoutCache(capacity: 128)
    var maxDelta: CGFloat = 0
    var reportLines: [String] = []

    for sample in samples {
      let attributed = AttributedString(sample.text)
      for textSize in ReadingTextSize.allCases {
        let typography = ReadingTypography(textSize: textSize, body: 17, name: 15, metadata: 13)
        for lineHeight in ReadingLineHeight.allCases {
          let spacing = CGFloat(
            lineHeight.spacing(size: Double(typography.bodySize), cjk: sample.cjk))
          let layout = cache.layout(
            attributed: attributed,
            width: columnWidth,
            fontSize: typography.bodySize,
            lineSpacing: spacing,
            lineLimit: nil,
            defaultRightToLeft: sample.rtl,
            tailMetrics: nil)

          let swiftUIView = Text(attributed)
            .font(.system(size: typography.bodySize))
            .lineSpacing(spacing)
            .multilineTextAlignment(sample.rtl ? .trailing : .leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: columnWidth, alignment: sample.rtl ? .trailing : .leading)
            .environment(\.layoutDirection, sample.rtl ? .rightToLeft : .leftToRight)
          let host = UIHostingController(rootView: swiftUIView)
          let swiftUISize = host.sizeThatFits(
            in: CGSize(width: columnWidth, height: 10_000))
          let delta = layout.height - swiftUISize.height
          maxDelta = max(maxDelta, abs(delta))
          let line =
            "[HEIGHT_PARITY] \(sample.name) size=\(textSize.rawValue)(\(Int(typography.bodySize))pt) lh=\(lineHeight.rawValue)(sp=\(spacing)) lines=\(layout.lines.count) swiftUI=\((swiftUISize.height * 100).rounded() / 100) textKit=\((layout.height * 100).rounded() / 100) delta=\((delta * 100).rounded() / 100)"
          reportLines.append(line)
          #expect(
            abs(delta) <= 1.0,
            "Height drift for \(sample.name) \(textSize.rawValue)/\(lineHeight.rawValue): swiftUI=\(swiftUISize.height) textKit=\(layout.height)"
          )
        }
      }
    }
    for line in reportLines { print(line) }
    print("[HEIGHT_PARITY] maxAbsDelta=\(maxDelta)pt")
  }

  /// Verifies link tap routes through injected `openURL` without opening the post, while
  /// non-link text tap falls through to open the post; and verifies text selection is enabled
  /// in detail/history (`UITextView`) while disabled in timeline rows.
  @Test(.timeLimit(.minutes(1)))
  func linkTapRoutesToOpenURLNonLinkTapOpensPostAndSelectionMatchesContext() async throws {
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()

    let url = try #require(URL(string: "https://example.invalid/article"))
    var text = AttributedString("Read https://example.invalid/article then tap plain words.")
    let range = try #require(text.range(of: "https://example.invalid/article"))
    text[range].link = url

    let post = PostRowModel(
      id: PostIdentity(postID: "link-hit-post"), owner: owner, revision: 1,
      author: UserRowModel(
        id: UserIdentity(userID: "author-1"), name: "Author", username: "author",
        avatar: nil, bio: nil, followers: nil, following: nil, available: true),
      text: text, createdAt: nil, counts: [:], media: [], quote: nil, repostedBy: nil,
      article: nil, available: true)

    var openedURLs: [URL] = []
    var openedRoutes: [AppRoute] = []

    // 1. Timeline row (non-selectable): link hit control catches link rect, returns nil on plain text.
    let timelineHost = UIHostingController(
      rootView: TimelinePostView(
        post: post, images: BodyTestImages(),
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
        expanded: false, openMedia: { _, _ in }
      )
      .frame(width: 340, alignment: .leading)
      .padding(16)
      .environment(\.openRoute, RouteOpener { openedRoutes.append($0) })
      .environment(
        \.openURL,
        OpenURLAction { target in
          openedURLs.append(target)
          return .handled
        }
      )
      .transformEnvironment(\.readingServices) { $0.preferences = preferences }
      .transformEnvironment(\.postContext) { $0.timelineContainerWidth = 380 })

    let (window, previous) = try makeWindow(rootViewController: timelineHost)
    defer { tearDown(window, restoring: previous) }

    try await waitForNativeFrame {
      timelineHost.view.layoutIfNeeded()
      return !self.findAll(PostTextLinkHitControl.self, in: timelineHost.view).isEmpty
    }
    // Timeline row must NOT mount a selectable UITextView.
    #expect(findAll(UITextView.self, in: timelineHost.view).isEmpty)

    let hitControl = try #require(findAll(PostTextLinkHitControl.self, in: timelineHost.view).first)
    let layout = try #require(hitControl.layout)
    let linkTarget = try #require(layout.links.first)
    let linkRect = try #require(linkTarget.rects.first)
    let linkCenter = CGPoint(x: linkRect.midX, y: linkRect.midY)

    // Hit-test inside link rect lands on PostTextLinkHitControl; invoking its action opens URL only.
    let windowLinkPoint = hitControl.convert(linkCenter, to: window)
    #expect(window.hitTest(windowLinkPoint, with: nil) === hitControl)
    hitControl.onOpenURL?(linkTarget.url)
    #expect(openedURLs == [url])
    #expect(openedRoutes.isEmpty)

    // Hit-test on plain non-link text ("Read" at x=4 or trailing plain words) bypasses PostTextLinkHitControl!
    let plainPoint = CGPoint(x: 4, y: linkRect.midY)
    #expect(hitControl.hitTest(plainPoint, with: nil) == nil)
    let windowPlainPoint = hitControl.convert(plainPoint, to: window)
    #expect(window.hitTest(windowPlainPoint, with: nil) !== hitControl)

    // 2. Detail focal post (selectable): mounts a read-only selectable UITextView with staticText trait.
    let detailHost = UIHostingController(
      rootView: TimelinePostView(
        post: post, images: BodyTestImages(),
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
        expanded: true, openMedia: { _, _ in }
      )
      .frame(width: 340, alignment: .leading)
      .padding(16)
      .environment(
        \.openURL,
        OpenURLAction { target in
          openedURLs.append(target)
          return .handled
        }
      )
      .transformEnvironment(\.readingServices) { $0.preferences = preferences }
      .transformEnvironment(\.postContext) { $0.timelineContainerWidth = 380 })
    window.rootViewController = detailHost
    try await waitForNativeFrame {
      detailHost.view.layoutIfNeeded()
      return !self.findAll(UITextView.self, in: detailHost.view).isEmpty
    }
    let textView = try #require(findAll(UITextView.self, in: detailHost.view).first)
    #expect(textView.isSelectable && !textView.isEditable && !textView.isScrollEnabled)
    #expect(textView.accessibilityIdentifier == "post-detail")
    #expect(textView.accessibilityTraits.contains(.staticText))
  }

  /// Verifies long-image export (`PostImageRenderer`) and timeline row (`TimelinePostView`)
  /// produce identical line breaks via the single `PostTextLayout` engine.
  @Test func longImageExportAndListRowShareIdenticalLineBreaks() throws {
    let text = AttributedString(
      "Comparing line breaks across timeline rows and exported sharing images with mixed English, 中文排版, and https://example.invalid/post."
    )
    let script = TextScript(text)
    let width: CGFloat = 340
    let spacing = CGFloat(ReadingLineHeight.standard.spacing(size: 17, cjk: script.cjk))
    let cache = PostTextLayoutCache(capacity: 32)
    let rowLayout = cache.layout(
      attributed: text, width: width, fontSize: 17, lineSpacing: spacing,
      lineLimit: nil, defaultRightToLeft: script.rightToLeft, tailMetrics: nil)

    let post = PostRowModel(
      id: PostIdentity(postID: "export-parity"), owner: owner, revision: 1,
      author: UserRowModel(
        id: UserIdentity(userID: "author-1"), name: "Author", username: "author",
        avatar: nil, bio: nil, followers: nil, following: nil, available: true),
      text: text, createdAt: nil, counts: [:], media: [], quote: nil, repostedBy: nil,
      article: nil, available: true)
    let snapshot = PostImageSnapshot(post)
    // PostImageCanvas uses `bodyWidth = limits.width - 48`, so `limits.width = width + 48`.
    let limits = PostImageExportLimits(width: width + 48, scale: 2)
    let rendered = try PostImageRenderer.render(
      snapshot, assets: PostImageAssets(), limits: limits,
      colorScheme: .light, dynamicType: .large, locale: Locale(identifier: "en_US"),
      layoutDirection: .leftToRight)
    #expect(rendered.width == Int((width + 48) * 2))
    #expect(rendered.height > Int(rowLayout.height * 2))

    // Export layout computed at the exact same column width hits the same line breaks.
    let exportLayout = cache.layout(
      attributed: try #require(snapshot.post.text), width: width, fontSize: 17,
      lineSpacing: spacing, lineLimit: nil, defaultRightToLeft: script.rightToLeft,
      tailMetrics: nil)
    #expect(exportLayout.lines.map(\.charLocation) == rowLayout.lines.map(\.charLocation))
    #expect(exportLayout.lines.map(\.charLength) == rowLayout.lines.map(\.charLength))
  }

  /// Verifies that scrolling back up through already-seen timeline rows reuses cached
  /// `PostTextLayout` instances with zero redundant TextKit layout computations.
  @Test(.timeLimit(.minutes(1)))
  func cellReuseOnScrollBackDoesNotRecomputeTextKitLayout() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "ranked")
    let authorID = UserIdentity(userID: "reuse-author")
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Reuse Author")
    author.username = .value("reuse_author")

    var posts: [PostPatch] = []
    var entries: [TimelineEntry] = []
    for index in 0..<40 {
      let id = PostIdentity(postID: "reuse-post-\(index)")
      var patch = PostPatch(id: id)
      patch.author = .value(authorID)
      let body =
        index.isMultiple(of: 5)
        ? (1...14).map { "Collapsible post \(index) line \($0) testing TextKit cache reuse." }
          .joined(separator: "\n")
        : "Short post \(index) verifying TextKit cache hit on scroll-back cell reuse."
      patch.content = .value(
        .plain(TextDocument(rawText: body, textRevision: "rev-\(index)", indexUnit: .utf16)))
      posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "reuse-entry-\(index)"),
          sortIndex: String(900_000 - index),
          content: .item(.post(.present(id), repost: nil))))
    }
    var delta = EntityDelta()
    delta.users = [author]
    delta.posts = posts

    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: BodyTestSource(entries: entries, delta: delta))
    let model = TimelinePageModel()
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()

    PostTextLayoutCache.shared.clear()
    PostTextLayoutCache.shared.resetStats()

    let host = UIHostingController(
      rootView: NavigationStack {
        TimelinePageView(
          query: query, account: owner, reader: reader, images: BodyTestImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          model: model)
      }
      .transformEnvironment(\.readingServices) { $0.preferences = preferences }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true))

    let (window, previous) = try makeWindow(rootViewController: host)
    defer {
      model.stop()
      tearDown(window, restoring: previous)
    }

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      guard let cv = self.findAll(UICollectionView.self, in: host.view).first else { return false }
      return cv.numberOfSections > 0 && cv.numberOfItems(inSection: 0) == 40
        && !cv.visibleCells.isEmpty
    }
    let cv = try #require(findAll(UICollectionView.self, in: host.view).first)
    let topOffset = -cv.adjustedContentInset.top

    // Scroll all the way down so every post is laid out once.
    var y = topOffset
    for _ in 0..<60 {
      let maxY = max(
        topOffset, cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
      if y >= maxY - 1 { break }
      y = min(y + 300, maxY)
      cv.setContentOffset(CGPoint(x: 0, y: y), animated: false)
      host.view.layoutIfNeeded()
      try await nextNativeFrame()
    }
    let computesAfterDown = PostTextLayoutCache.shared.layoutComputeCount
    #expect(
      computesAfterDown == 40,
      "Expected 40 unique layouts on first pass, got \(computesAfterDown)")

    // Reset stats (keep cache!) and scroll all the way back up.
    PostTextLayoutCache.shared.resetStats()
    for _ in 0..<60 {
      if y <= topOffset + 1 { break }
      y = max(y - 300, topOffset)
      cv.setContentOffset(CGPoint(x: 0, y: y), animated: false)
      host.view.layoutIfNeeded()
      try await nextNativeFrame()
    }
    #expect(
      PostTextLayoutCache.shared.layoutComputeCount == 0,
      "Expected 0 TextKit recomputations on scroll-back reuse, got \(PostTextLayoutCache.shared.layoutComputeCount)"
    )
    #expect(PostTextLayoutCache.shared.cacheHitCount > 30)
  }
}
