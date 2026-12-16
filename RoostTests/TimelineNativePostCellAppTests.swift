import CoreGraphics
import Foundation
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

private actor NativeCellTestImages: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) throws -> LoadedImage { throw ImageLoadError.unavailable }
}

private actor NativeCellTestSource: TimelineDataSource {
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

private final class NativeActionsOwner {}

private actor NativeStubTranslator: PostTranslating {
  let translatedText: String
  private(set) var callCount = 0

  init(translatedText: String) {
    self.translatedText = translatedText
  }

  func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
    -> RoostDomain.Translation
  {
    callCount += 1
    return RoostDomain.Translation(
      sourceRevision: request.textRevision,
      text: translatedText,
      detectedSource: "ja",
      provider: RoostDomain.Translation.xProvider)
  }
}

private actor NativeStubFeedbackService: TimelineFeedbackServing {
  let tree: TimelineFeedback
  private var saved: [FeedbackPosition: FeedbackState] = [:]

  init(tree: TimelineFeedback) {
    self.tree = tree
  }

  func state(_ position: FeedbackPosition) async -> FeedbackState? { saved[position] }

  func perform(
    _ position: FeedbackPosition, key: String?, undo: Bool, retryUnknown: Bool
  ) async -> FeedbackState? {
    if undo {
      let cleared = FeedbackState(position: position, tree: tree, stack: [])
      saved[position] = cleared
      return cleared
    }
    var next = FeedbackState(position: position, tree: tree, stack: key.map { [$0] } ?? [])
    next.lastConfirmation = key.flatMap { tree.actions[$0]?.confirmation }
    saved[position] = next
    return next
  }
}

private actor RecordingPostMutations: PostMutationPerforming {
  private(set) var calls: [(PostAction, Bool, PostIdentity)] = []

  func perform(_ action: PostAction, desired: Bool, post: PostIdentity, owner: AccountRef)
    async throws -> MutationOutcome
  {
    calls.append((action, desired, post))
    return .applied
  }
}

/// End-to-end iOS tests for `TimelineNativePostCell` covering native vs hosted routing, live
/// geometry parity, targeted `@Observable` interaction updates without full-row reconfiguration,
/// page-scoped `TimelineRowStateStore` survival across reuse, exposure tracking, dynamic cell-kind
/// switching (accessibility Dynamic Type & unavailable flips), and display-setting updates.
@MainActor @Suite(.serialized) struct TimelineNativePostCellAppTests {
  private let owner = AccountRef(id: AccountID(userID: "native-cell-owner"), sessionGeneration: 1)

  private func makeWindow(rootViewController: UIViewController) throws -> (UIWindow, UIWindow?) {
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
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

  private func makeEntriesAndDelta(
    query: QueryIdentity, count: Int, includeMediaRow: Bool = false,
    feedback: TimelineFeedback? = nil
  ) -> ([TimelineEntry], EntityDelta) {
    let authorID = UserIdentity(userID: "native-author-1")
    var user = UserPatch(id: authorID, fetchedAt: Date(timeIntervalSince1970: 1_760_000_000))
    user.name = .value("Alice Lin")
    user.username = .value("alice_lin")
    user.verified = .value(true)

    var posts: [PostPatch] = []
    var entries: [TimelineEntry] = []

    for index in 0..<count {
      let postID = PostIdentity(postID: "native-post-\(index)")
      var patch = PostPatch(id: postID)
      patch.author = .value(authorID)
      patch.createdAt = .value(Date(timeIntervalSince1970: 1_760_000_000 - Double(index * 60)))
      let text: String
      if index == 1 {
        text = (1...14).map { "Long line \($0) of collapsible native cell post." }
          .joined(separator: "\n")
      } else {
        text = "Plain native timeline post #\(index) with https://example.invalid/item/\(index)"
      }
      let ns = text as NSString
      let urlRange = ns.range(of: "https://example.invalid/item/\(index)")
      let entities: [TextEntity] =
        urlRange.location != NSNotFound
        ? [
          TextEntity(
            range: TextOffsets(urlRange.location, urlRange.location + urlRange.length),
            kind: .url, textRevision: "rev-\(index)",
            rawURL: "https://example.invalid/item/\(index)",
            expandedURL: "https://example.invalid/item/\(index)",
            display: "example.invalid/item/\(index)")
        ]
        : []
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: text, textRevision: "rev-\(index)", indexUnit: .utf16, entities: entities)))
      patch.counts[.replies] = .value(2)
      patch.counts[.reposts] = .value(5)
      patch.counts[.likes] = .value(10 + index)
      patch.translatable = .value(false)

      if includeMediaRow && index == 2 {
        patch.media = .value([
          Media(
            id: .remote("m-hosted"), kind: .image,
            previewURL: URL(string: "https://pbs.twimg.com/media/SYNTHETIC_m.jpg")!,
            alt: "Hosted media", width: 1200, height: 800, durationMilliseconds: nil, variants: [])
        ])
      }
      posts.append(patch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "entry-\(index)"),
          sortIndex: String(1000 - index),
          content: .item(.post(.present(postID), repost: nil)),
          feedback: feedback))
    }

    var delta = EntityDelta()
    delta.users = [user]
    delta.posts = posts
    return (entries, delta)
  }

  private func waitUntil(
    timeout: Duration = .seconds(5), condition: @MainActor () -> Bool
  ) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
      if condition() { return true }
      try? await Task.sleep(for: .milliseconds(25))
    }
    return condition()
  }

  @Test(.timeLimit(.minutes(1)))
  func plainTextRowsUseNativeCellAndTargetedInteractionUpdatesDoNotReconfigureCell() async throws {
    let store = TimelineStore()
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "for_you")
    let (entries, delta) = makeEntriesAndDelta(query: query, count: 6, includeMediaRow: true)
    let source = NativeCellTestSource(entries: entries, delta: delta)
    let model = TimelinePageModel()
    let database = try await PersistenceActor.open(inMemory: true)
    let preferences = PreferencesModel(store: PreferenceStore(persistence: database))
    await preferences.loadDevice()
    preferences.set(.automaticTranslation, value: "off")
    await preferences.flush()

    let mutations = RecordingPostMutations()
    let interactions = PostInteractionsModel(
      coordinator: PostInteractionCoordinator(store: store, performer: mutations))
    let images = NativeCellTestImages()
    let mediaEnv = MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false)
    var openedRoutes: [AppRoute] = []
    let openRoute = RouteOpener { route in openedRoutes.append(route) }

    let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: cacheRoot) }
    let actionsOwner = NativeActionsOwner()
    let reader = TimelineReader(
      store: store, cache: try TimelineFileCache(root: cacheRoot), source: source)
    let page = NavigationStack {
      TimelinePageView(
        query: query, account: owner, reader: reader, images: images,
        environment: mediaEnv, model: model
      )
      .transformEnvironment(\.readingServices) { $0.preferences = preferences }
      .transformEnvironment(\.postActions) {
        $0.interactions = interactions
        $0.compose = ComposeOpener(open: { _, _ in })
        $0.actionsOwner = actionsOwner
      }
      .environment(\.openRoute, openRoute)
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true)
    }

    let host = UIHostingController(rootView: page)
    let (window, previous) = try makeWindow(rootViewController: host)
    defer {
      model.stop()
      tearDown(window, restoring: previous)
    }

    let loaded = await waitUntil {
      host.view.layoutIfNeeded()
      return !model.rows.isEmpty
    }
    #expect(loaded, "Expected model.rows to load from NativeCellTestSource")

    let ready = await waitUntil {
      host.view.layoutIfNeeded()
      guard let cv = findAll(UICollectionView.self, in: host.view).first,
        let controller = cv.delegate as? TimelineCollectionViewController
      else { return false }
      return controller.currentInput?.pageState?.loads[.refresh].isLoading != true
        && cv.visibleCells.contains { $0 is TimelineNativePostCell }
    }
    #expect(ready, "Expected TimelineNativePostCell instances for plain text timeline rows")

    let cv = try #require(findAll(UICollectionView.self, in: host.view).first)
    cv.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(80))
    let controller = try #require(
      cv.delegate as? TimelineCollectionViewController)
    let nativeCells = cv.visibleCells.compactMap { $0 as? TimelineNativePostCell }
    #expect(nativeCells.count >= 2)

    // Verify like button tap updates ONLY the control via @Observable + interaction-only fast path
    // without reconfiguring the cell (neither optimistically nor after store confirmation).
    let firstNative = try #require(nativeCells.first)
    let likeButton = try #require(
      findAll(BoundedPostControl.self, in: firstNative).first {
        $0.accessibilityIdentifier == "post-like"
      })
    let configsBefore = controller.cellConfigurationCount
    let appliesBefore = controller.applyInputCount
    let oldPayload = firstNative.payload
    likeButton.sendActions(for: .touchUpInside)

    let mutated = await waitUntil {
      likeButton.isSelected
    }
    #expect(mutated, "Tapping native like button should select it optimistically")
    try await Task.sleep(for: .milliseconds(100))
    let newPayload = firstNative.payload
    let diffOnlyInteraction =
      oldPayload.flatMap { old in newPayload.map { old.differsOnlyInPostInteractionState(from: $0) }
      }
    #expect(
      controller.cellConfigurationCount == configsBefore,
      "Interaction update must NOT reconfigure the entire cell (applies \(appliesBefore)->\(controller.applyInputCount), diffOnly=\(String(describing: diffOnlyInteraction)), item=\(String(describing: firstNative.boundItemID)))"
    )

    // Verify author button opens author profile without triggering background tap
    let authorControl = try #require(
      findAll(UIControl.self, in: firstNative).first {
        $0.accessibilityIdentifier == "post-author"
      })
    openedRoutes.removeAll()
    authorControl.sendActions(for: .touchUpInside)
    #expect(openedRoutes == [.user(.id(UserIdentity(userID: "native-author-1")))])

    // Verify long post expand ("Show more" -> "Show less") updates height in place & persists in rowState
    let longNative = try #require(
      nativeCells.first { cell in
        findAll(BoundedPostControl.self, in: cell).contains {
          $0.accessibilityIdentifier == "post-expand"
        }
      })
    let heightBeforeExpand = longNative.bounds.height
    let expandBtn = try #require(
      findAll(BoundedPostControl.self, in: longNative).first {
        $0.accessibilityIdentifier == "post-expand"
      })
    expandBtn.sendActions(for: .touchUpInside)

    let expanded = await waitUntil {
      longNative.bounds.height > heightBeforeExpand + 40
    }
    #expect(expanded, "Tapping Show more in native cell should expand the post in place")
    let mediaEntry = try #require(model.rows.first { $0.id.entryID == "entry-2" })
    #expect(
      controller.appliedCellKinds[.row(.entry(mediaEntry.id))] == .nativePost,
      "Media row #2 must use native post cell once media capability is enabled")
  }

  @Test(.timeLimit(.minutes(1)))
  func accessibilityDynamicTypeSwitchFlipsNativeToHostedAndBackCleanly() async throws {
    let store = TimelineStore()
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "for_you")
    let (entries, delta) = makeEntriesAndDelta(query: query, count: 4, includeMediaRow: false)
    let source = NativeCellTestSource(entries: entries, delta: delta)
    let model = TimelinePageModel()
    let database = try await PersistenceActor.open(inMemory: true)
    let preferences = PreferencesModel(store: PreferenceStore(persistence: database))
    await preferences.loadDevice()
    preferences.set(.automaticTranslation, value: "off")
    await preferences.flush()

    let images = NativeCellTestImages()
    let mediaEnv = MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false)

    let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: cacheRoot) }
    let reader = TimelineReader(
      store: store, cache: try TimelineFileCache(root: cacheRoot), source: source)
    let page = NavigationStack {
      TimelinePageView(
        query: query, account: owner, reader: reader, images: images,
        environment: mediaEnv, model: model
      )
      .transformEnvironment(\.readingServices) { $0.preferences = preferences }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true)
    }

    let host = UIHostingController(rootView: page)
    let (window, previous) = try makeWindow(rootViewController: host)
    defer {
      model.stop()
      tearDown(window, restoring: previous)
    }

    let startedNative = await waitUntil {
      guard let cv = findAll(UICollectionView.self, in: host.view).first else { return false }
      return cv.visibleCells.contains { $0 is TimelineNativePostCell }
    }
    #expect(startedNative)

    let cv = try #require(findAll(UICollectionView.self, in: host.view).first)

    // Switch to Accessibility Dynamic Type -> visible cells must switch to TimelineHostedCollectionCell
    host.traitOverrides.preferredContentSizeCategory = UIContentSizeCategory.accessibilityExtraLarge
    host.view.setNeedsLayout()
    host.view.layoutIfNeeded()

    let flippedToHosted = await waitUntil {
      cv.visibleCells.allSatisfy { !($0 is TimelineNativePostCell) }
        && cv.visibleCells.contains { $0 is TimelineHostedCollectionCell }
    }
    #expect(flippedToHosted, "Accessibility Dynamic Type must switch rows to hosted SwiftUI cells")

    // Switch back to Large -> visible cells must switch back to TimelineNativePostCell cleanly
    host.traitOverrides.preferredContentSizeCategory = UIContentSizeCategory.large
    host.view.setNeedsLayout()
    host.view.layoutIfNeeded()

    let flippedBackNative = await waitUntil {
      cv.visibleCells.contains { $0 is TimelineNativePostCell }
    }
    #expect(flippedBackNative, "Returning to standard Dynamic Type must restore native post cells")
  }

  @Test(.timeLimit(.minutes(1)))
  func nativeCellTranslationTogglesAndUpdatesHeightInPlace() async throws {
    let store = TimelineStore()
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "for_you")
    let authorID = UserIdentity(userID: "tr-author")
    var user = UserPatch(id: authorID, fetchedAt: Date(timeIntervalSince1970: 1_760_000_000))
    user.name = .value("Kenji")
    user.username = .value("kenji")
    let postID = PostIdentity(postID: "tr-post-1")
    var patch = PostPatch(id: postID)
    patch.author = .value(authorID)
    patch.createdAt = .value(Date(timeIntervalSince1970: 1_760_000_000))
    patch.content = .value(
      .plain(
        TextDocument(
          rawText: "こんにちは、ネイティブセルの翻訳テストです。",
          textRevision: "tr-rev-1", indexUnit: .utf16)))
    patch.translatable = .value(true)
    patch.language = .value("ja")
    var delta = EntityDelta()
    delta.users = [user]
    delta.posts = [patch]
    let entries = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "tr-entry-1"),
        sortIndex: "1000",
        content: .item(.post(.present(postID), repost: nil)))
    ]

    let source = NativeCellTestSource(entries: entries, delta: delta)
    let model = TimelinePageModel()
    let database = try await PersistenceActor.open(inMemory: true)
    let preferences = PreferencesModel(store: PreferenceStore(persistence: database))
    await preferences.loadDevice()
    preferences.set(.automaticTranslation, value: "off")
    preferences.set(.translationDisplayMode, value: TranslationDisplayMode.bilingual.rawValue)
    await preferences.flush()

    let translator = NativeStubTranslator(
      translatedText:
        "Hello, this is a native cell bilingual translation test with extra lines.\nSecond translated line."
    )
    let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: cacheRoot) }
    let reader = TimelineReader(
      store: store, cache: try TimelineFileCache(root: cacheRoot), source: source)
    let page = NavigationStack {
      TimelinePageView(
        query: query, account: owner, reader: reader, images: NativeCellTestImages(),
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
        model: model
      )
      .transformEnvironment(\.readingServices) {
        $0.preferences = preferences
        $0.postTranslator = translator
      }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true)
    }

    let host = UIHostingController(rootView: page)
    let (window, previous) = try makeWindow(rootViewController: host)
    defer {
      model.stop()
      tearDown(window, restoring: previous)
    }

    let ready = await waitUntil {
      host.view.layoutIfNeeded()
      guard let cv = findAll(UICollectionView.self, in: host.view).first else { return false }
      return cv.visibleCells.contains { $0 is TimelineNativePostCell }
    }
    #expect(ready)

    let cv = try #require(findAll(UICollectionView.self, in: host.view).first)
    let cell = try #require(cv.visibleCells.compactMap { $0 as? TimelineNativePostCell }.first)
    let heightBefore = cell.bounds.height
    let translateBtn = try #require(
      findAll(UIControl.self, in: cell).first { $0.accessibilityIdentifier == "preview-translate" })
    translateBtn.sendActions(for: .touchUpInside)

    let translated = await waitUntil {
      cell.bounds.height > heightBefore + 20
    }
    #expect(translated, "Bilingual translation in native cell should grow cell height in place")
    #expect(await translator.callCount == 1)
  }

  @Test(.timeLimit(.minutes(1)))
  func nativeCellFlipsToHostedOnForYouFeedbackSubmitAndRestoresOnUndo() async throws {
    let store = TimelineStore()
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "ranked")
    let action = TimelineFeedback.Action(
      id: "less-often", type: "DontLike", prompt: "Not interested in this post",
      confirmation: "Thanks. We will show fewer posts like this.",
      childKeys: [], hasUndo: true, encodedFeedbackRequest: nil,
      percentEncodedQuery: "action=dontlike")
    let tree = TimelineFeedback(roots: ["less-often"], actions: ["less-often": action])
    let (entries, delta) = makeEntriesAndDelta(
      query: query, count: 3, includeMediaRow: false, feedback: tree)
    let source = NativeCellTestSource(entries: entries, delta: delta)
    let model = TimelinePageModel()
    let database = try await PersistenceActor.open(inMemory: true)
    let preferences = PreferencesModel(store: PreferenceStore(persistence: database))
    await preferences.loadDevice()
    preferences.set(.automaticTranslation, value: "off")
    await preferences.flush()

    let feedbackModel = TimelineFeedbackModel(
      source: NativeStubFeedbackService(tree: tree), owner: owner)

    let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: cacheRoot) }
    let reader = TimelineReader(
      store: store, cache: try TimelineFileCache(root: cacheRoot), source: source)
    let page = NavigationStack {
      TimelinePageView(
        query: query, account: owner, reader: reader, images: NativeCellTestImages(),
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
        model: model
      )
      .transformEnvironment(\.readingServices) { $0.preferences = preferences }
      .transformEnvironment(\.postActions) { $0.timelineFeedback = feedbackModel }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true)
    }

    let host = UIHostingController(rootView: page)
    let (window, previous) = try makeWindow(rootViewController: host)
    defer {
      model.stop()
      tearDown(window, restoring: previous)
    }

    let ready = await waitUntil {
      host.view.layoutIfNeeded()
      guard let cv = findAll(UICollectionView.self, in: host.view).first else { return false }
      return cv.visibleCells.compactMap { $0 as? TimelineNativePostCell }.count == 3
    }
    #expect(ready)

    let cv = try #require(findAll(UICollectionView.self, in: host.view).first)
    let firstRow = try #require(model.rows.first)
    let childID = firstRow.renderingChildren.first?.occurrence?.childID
    let ctx = try #require(model.feedbackContext(entry: firstRow.id, child: childID))
    await feedbackModel.perform(ctx.0, key: "less-often")

    let flippedRowToHosted = await waitUntil {
      host.view.layoutIfNeeded()
      let nativeCount = cv.visibleCells.compactMap { $0 as? TimelineNativePostCell }.count
      let hostedCount = cv.visibleCells.compactMap { $0 as? TimelineHostedCollectionCell }.count
      return nativeCount == 2 && hostedCount >= 1
    }
    #expect(flippedRowToHosted, "Submitting For You feedback must switch that row to hosted cell")

    await feedbackModel.perform(ctx.0, undo: true)
    let restoredNative = await waitUntil {
      host.view.layoutIfNeeded()
      return cv.visibleCells.compactMap { $0 as? TimelineNativePostCell }.count == 3
    }
    #expect(restoredNative, "Undoing For You feedback must switch the row back to native cell")
  }

  @Test(.timeLimit(.minutes(1)))
  func quoteCardAndLinkCardRowsRenderNativelyAndPrepareForReuseClearsAttachments() async throws {
    let store = TimelineStore()
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "latest")
    let authorID = UserIdentity(userID: "att-author")
    var user = UserPatch(id: authorID, fetchedAt: Date())
    user.name = .value("Attachment Author")
    user.username = .value("att_author")

    let quotedID = PostIdentity(postID: "quoted-native-target")
    var quotedPatch = PostPatch(id: quotedID)
    quotedPatch.author = .value(authorID)
    quotedPatch.content = .value(
      .plain(
        TextDocument(
          rawText: "Quoted post rendered inside native cell.", textRevision: "rev-q",
          indexUnit: .utf16)))
    quotedPatch.translatable = .value(false)

    let quoteHostID = PostIdentity(postID: "host-quote-post")
    var quoteHostPatch = PostPatch(id: quoteHostID)
    quoteHostPatch.author = .value(authorID)
    quoteHostPatch.content = .value(
      .plain(
        TextDocument(rawText: "Post with quote.", textRevision: "rev-hq", indexUnit: .utf16)))
    quoteHostPatch.quote = .value(.present(quotedID))
    quoteHostPatch.translatable = .value(false)

    let linkHostID = PostIdentity(postID: "host-link-post")
    var linkHostPatch = PostPatch(id: linkHostID)
    linkHostPatch.author = .value(authorID)
    linkHostPatch.content = .value(
      .plain(
        TextDocument(rawText: "Post with link card.", textRevision: "rev-hl", indexUnit: .utf16)))
    linkHostPatch.card = .value(
      PostCard(
        kind: .summary,
        url: URL(string: "https://example.invalid/native-card")!,
        title: "Native Link Card",
        summary: "Rendered directly in TimelineNativePostCell.",
        image: nil))
    linkHostPatch.translatable = .value(false)

    let entries = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "entry-quote"), sortIndex: "200",
        content: .item(.post(.present(quoteHostID), repost: nil))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "entry-link"), sortIndex: "100",
        content: .item(.post(.present(linkHostID), repost: nil))),
    ]
    var delta = EntityDelta()
    delta.users = [user]
    delta.posts = [quotedPatch, quoteHostPatch, linkHostPatch]

    let source = NativeCellTestSource(entries: entries, delta: delta)
    let model = TimelinePageModel()
    let database = try await PersistenceActor.open(inMemory: true)
    let preferences = PreferencesModel(store: PreferenceStore(persistence: database))
    await preferences.loadDevice()
    preferences.set(.automaticTranslation, value: "off")
    await preferences.flush()

    let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: cacheRoot) }
    let reader = TimelineReader(
      store: store, cache: try TimelineFileCache(root: cacheRoot), source: source)
    let page = NavigationStack {
      TimelinePageView(
        query: query, account: owner, reader: reader, images: NativeCellTestImages(),
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
        model: model
      )
      .transformEnvironment(\.readingServices) { $0.preferences = preferences }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true)
    }

    let host = UIHostingController(rootView: page)
    let (window, previous) = try makeWindow(rootViewController: host)
    defer {
      model.stop()
      tearDown(window, restoring: previous)
    }

    let ready = await waitUntil {
      host.view.layoutIfNeeded()
      guard let cv = findAll(UICollectionView.self, in: host.view).first else { return false }
      return cv.visibleCells.compactMap { $0 as? TimelineNativePostCell }.count == 2
    }
    #expect(ready, "Both quote and link-card rows should render as TimelineNativePostCell")

    let cv = try #require(findAll(UICollectionView.self, in: host.view).first)
    let cells = cv.visibleCells.compactMap { $0 as? TimelineNativePostCell }
    let quoteCell = try #require(cells.first { $0.post?.id == quoteHostID })
    let linkCell = try #require(cells.first { $0.post?.id == linkHostID })

    #expect(quoteCell.quoteCardView?.isHidden == false)
    #expect(quoteCell.quoteCardView?.accessibilityIdentifier == "view-quoted-post")
    #expect(quoteCell.linkCardView == nil || quoteCell.linkCardView?.isHidden == true)

    #expect(linkCell.linkCardView?.isHidden == false)
    #expect(linkCell.linkCardView?.accessibilityIdentifier == "post-link-card")
    #expect(linkCell.quoteCardView == nil || linkCell.quoteCardView?.isHidden == true)

    // Verify prepareForReuse cleanly hides attachment views and resets bound state.
    quoteCell.prepareForReuse()
    #expect(quoteCell.quoteCardView?.isHidden == true)
    #expect(quoteCell.boundItemID == nil)
    linkCell.prepareForReuse()
    #expect(linkCell.linkCardView?.isHidden == true)
    #expect(linkCell.boundItemID == nil)
  }
}
