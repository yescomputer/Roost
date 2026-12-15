import Foundation
import Observation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

private actor TranslationAppImages: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) throws -> LoadedImage { throw ImageLoadError.unavailable }
}

private actor TranslationAppSource: PostTranslating {
  let events = TestEvents<PostTranslationRequest>()
  var requests: [PostTranslationRequest] = []
  func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
    -> RoostDomain.Translation
  {
    requests.append(request)
    events.send(request)
    return RoostDomain.Translation(
      sourceRevision: request.textRevision, text: "Visible post translation",
      detectedSource: "ja", provider: "x")
  }
}

@Suite(.serialized) @MainActor struct PostTranslationAppTests {
  @Test(.timeLimit(.minutes(1))) func onlyVisiblePostsTranslateAfterOptIn() async throws {
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    // Translations show by default; these posts start in their own text.
    preferences.set(.automaticTranslation, value: "off")
    await preferences.flush()
    let source = TranslationAppSource()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let visibleCell = TimelineHostedCellVisibility()
    visibleCell.update(displayed: true, fraction: 1.0)
    let offscreenCell = TimelineHostedCellVisibility()
    offscreenCell.endDisplay()
    let host = UIHostingController(
      rootView: VStack {
        post("visible")
          .transformEnvironment(\.postContext) { $0.hostedCellVisibility = visibleCell }
        post("offscreen")
          .transformEnvironment(\.postContext) { $0.hostedCellVisibility = offscreenCell }
      }
      .transformEnvironment(\.readingServices) {
        $0.preferences = preferences
        $0.postTranslator = source
      }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }
    try await waitForNativeFrame { host.view.window != nil }
    #expect(await source.requests.isEmpty)
    preferences.set(.automaticTranslation, value: "on")
    await preferences.flush()
    let request = try await source.events.next()
    #expect(request.post.postID == "visible")
    #expect(await source.requests.count == 1)
  }

  @Test(.timeLimit(.minutes(1)))
  func focalDetailCopyTranslationWritesTranslatedTextWhileCopyOriginalKeepsOriginal()
    async throws
  {
    let owner = AccountRef(id: AccountID(userID: "local-reader"), sessionGeneration: 1)
    let focalID = PostIdentity(postID: "focal-copy-1")
    let replyID = PostIdentity(postID: "reply-copy-2")
    let originalText = "今日は新しい合成データで Roost を試しました。"
    let translatedText = "Visible post translation"
    let focalRow = PostRowModel(
      id: focalID, owner: owner, revision: 1, author: nil,
      text: AttributedString(originalText), createdAt: nil, counts: [:], media: [], quote: nil,
      repostedBy: nil, article: nil, available: true, translatable: true)
    let replyRow = PostRowModel(
      id: replyID, owner: owner, revision: 1, author: nil,
      text: AttributedString("返信のテストです。"), createdAt: nil, counts: [:], media: [], quote: nil,
      repostedBy: nil, article: nil, available: true, translatable: true)
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    // Translations show by default; these posts start in their own text.
    preferences.set(.automaticTranslation, value: "off")
    await preferences.flush()
    let source = TranslationAppSource()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: FocalTranslationCopyHarness(
        owner: owner, focalID: focalID, focalRow: focalRow, replyRow: replyRow,
        preferences: preferences, source: source))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }
    func controls(in view: UIView, id: String) -> [BoundedPostControl] {
      let current: [BoundedPostControl] =
        if let control = view as? BoundedPostControl, control.accessibilityIdentifier == id {
          [control]
        } else {
          []
        }
      return current + view.subviews.flatMap { controls(in: $0, id: id) }
    }

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return controls(in: host.view, id: "translate").count == 1
        && controls(in: host.view, id: "preview-translate").count == 1
    }
    // Before translation, copy translation is absent.
    #expect(controls(in: host.view, id: "post-translation-copy").isEmpty)

    // Translate the non-focal reply: copy translation must remain absent for non-focal rows.
    let replyTranslate = try #require(controls(in: host.view, id: "preview-translate").first)
    replyTranslate.sendActions(for: .touchUpInside)
    _ = try await source.events.next()
    let showTranslationTitle = String(localized: "Show translation")
    let copyTranslationTitle = String(localized: "Copy translation")
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return controls(in: host.view, id: "preview-translate").first?.currentTitle
        != showTranslationTitle
    }
    #expect(controls(in: host.view, id: "post-translation-copy").isEmpty)

    // Translate the focal post: copy translation appears with >=44pt hit target and copies translation.
    let focalTranslate = try #require(controls(in: host.view, id: "translate").first)
    focalTranslate.sendActions(for: .touchUpInside)
    _ = try await source.events.next()
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return controls(in: host.view, id: "post-translation-copy").count == 1
    }
    let copyButton = try #require(controls(in: host.view, id: "post-translation-copy").first)
    #expect(copyButton.bounds.width >= 44 && copyButton.bounds.height >= 44)
    #expect(copyButton.currentTitle == copyTranslationTitle)

    UIPasteboard.general.string = "sentinel"
    copyButton.sendActions(for: .touchUpInside)
    #expect(UIPasteboard.general.string == translatedText)
    // Original copy always stays original even while translation is shown.
    #expect(PostTranslationCopy.originalText(for: focalRow) == originalText)

    // Showing original hides copy translation again.
    let showOriginal = try #require(controls(in: host.view, id: "translate").first)
    showOriginal.sendActions(for: .touchUpInside)
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return controls(in: host.view, id: "post-translation-copy").isEmpty
    }

    // Verify both en and zh-Hans localizations are present in the main app bundle.
    for (lang, expected) in [("en", "Copy translation"), ("zh-Hans", "复制译文")] {
      let path = try #require(Bundle.main.path(forResource: lang, ofType: "lproj"))
      let bundle = try #require(Bundle(path: path))
      #expect(
        bundle.localizedString(forKey: "Copy translation", value: nil, table: nil) == expected)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func independentQuoteTranslationAndSceneSkipTogglesRespectSettings() async throws {
    let owner = AccountRef(id: AccountID(userID: "local-reader"), sessionGeneration: 1)
    let quote = QuoteRowModel(
      id: PostIdentity(postID: "quoted-1"), author: "Quoted Author",
      text: AttributedString("Bonjour tout le monde."), available: true, username: "quoted",
      translatable: true, language: "fr")
    let row = PostRowModel(
      id: PostIdentity(postID: "outer-1"), owner: owner, revision: 1, author: nil,
      text: AttributedString("今日は晴れです。"), createdAt: nil, counts: [:], media: [], quote: quote,
      repostedBy: nil, article: nil, available: true, translatable: true, language: "ja")

    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    // Skip Japanese for automatic translation, keep quotes auto-translating in bilingual mode.
    preferences.set(.translationSkipLanguages, value: "ja")
    preferences.set(.translationDisplayMode, value: TranslationDisplayMode.bilingual.rawValue)
    preferences.set(.autoTranslateTimelinePosts, value: "on")
    preferences.set(.autoTranslateQuotes, value: "on")
    await preferences.flush()

    let source = TranslationAppSource()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let visibleCell = TimelineHostedCellVisibility()
    visibleCell.update(displayed: true, fraction: 1.0)
    let host = UIHostingController(
      rootView: ScrollView {
        TimelinePostView(
          post: row, images: TranslationAppImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          openMedia: { _, _ in })
      }
      .frame(width: 350)
      .transformEnvironment(\.postContext) { $0.hostedCellVisibility = visibleCell }
      .transformEnvironment(\.readingServices) {
        $0.preferences = preferences
        $0.postTranslator = source
      }
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    // Only the French quoted post auto-translates; the skipped Japanese outer post stays idle.
    let autoRequest = try await source.events.next()
    #expect(autoRequest.post.postID == "quoted-1")
    #expect(await source.requests.count == 1)

    func controls(in view: UIView, id: String) -> [BoundedPostControl] {
      let current: [BoundedPostControl] =
        if let control = view as? BoundedPostControl, control.accessibilityIdentifier == id {
          [control]
        } else {
          []
        }
      return current + view.subviews.flatMap { controls(in: $0, id: id) }
    }

    // Manual translation on the skipped outer post remains usable and independent of quote state.
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return controls(in: host.view, id: "preview-translate").count == 1
        && controls(in: host.view, id: "quote-translate").count == 1
    }
    let outerTranslate = try #require(controls(in: host.view, id: "preview-translate").first)
    outerTranslate.sendActions(for: .touchUpInside)
    let manualRequest = try await source.events.next()
    #expect(manualRequest.post.postID == "outer-1")
    #expect(await source.requests.count == 2)
  }

  @Test(.timeLimit(.minutes(1)))
  func inlinePostAndQuoteTranslationSurviveRecreationWithoutDuplicateRequests()
    async throws
  {
    let owner = AccountRef(id: AccountID(userID: "local-reader"), sessionGeneration: 1)
    let quote = QuoteRowModel(
      id: PostIdentity(postID: "recycled-quote-1"), author: "Quoted Author",
      text: AttributedString("Bonjour tout le monde."), available: true, username: "quoted",
      translatable: true, language: "fr")
    let row = PostRowModel(
      id: PostIdentity(postID: "recycled-outer-1"), owner: owner, revision: 1, author: nil,
      text: AttributedString("今日は晴れです。"), createdAt: nil, counts: [:], media: [], quote: quote,
      repostedBy: nil, article: nil, available: true, translatable: true, language: "ja")

    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    preferences.set(.automaticTranslation, value: "off")
    await preferences.flush()

    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "ranked")
    let entry1 = EntryIdentity(query: query, entryID: "tr-occ-1")
    let entry2 = EntryIdentity(query: query, entryID: "tr-occ-2")
    let rowState = TimelineRowStateStore()
    let harnessState = RecycledTranslationHarnessState()
    let source = TranslationAppSource()

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previousKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: RecycledTranslationHarnessView(
        row: row, entry1: entry1, entry2: entry2, rowState: rowState, preferences: preferences,
        source: source, state: harnessState))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousKey?.makeKey()
    }

    func controls(in view: UIView, id: String) -> [BoundedPostControl] {
      let current: [BoundedPostControl] =
        if let control = view as? BoundedPostControl, control.accessibilityIdentifier == id {
          [control]
        } else {
          []
        }
      return current + view.subviews.flatMap { controls(in: $0, id: id) }
    }
    func sortedControls(id: String) -> [BoundedPostControl] {
      controls(in: host.view, id: id).sorted {
        $0.convert($0.bounds, to: host.view).minY < $1.convert($1.bounds, to: host.view).minY
      }
    }

    let showTranslationTitle = String(localized: "Show translation")
    let showOriginalTitle = String(localized: "Show original")

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return sortedControls(id: "preview-translate").count == 2
        && sortedControls(id: "quote-translate").count == 2
    }

    // Translate only occurrence 1 (outer post + inline quote).
    sortedControls(id: "preview-translate")[0].sendActions(for: .touchUpInside)
    _ = try await source.events.next()
    sortedControls(id: "quote-translate")[0].sendActions(for: .touchUpInside)
    _ = try await source.events.next()

    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      let posts = sortedControls(id: "preview-translate")
      let quotes = sortedControls(id: "quote-translate")
      return posts.count == 2 && posts[0].currentTitle == showOriginalTitle
        && posts[1].currentTitle == showTranslationTitle
        && quotes.count == 2 && quotes[0].currentTitle == showOriginalTitle
        && quotes[1].currentTitle == showTranslationTitle
    }
    #expect(await source.requests.count == 2)

    // Recreate completely new row view instances (simulating cell recycling) and confirm both
    // translations remain shown on occurrence 1 with zero duplicate requests while occurrence 2
    // stays untranslated.
    let oldPostTranslateControl = sortedControls(id: "preview-translate")[0]
    harnessState.generation += 1
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      let posts = sortedControls(id: "preview-translate")
      let quotes = sortedControls(id: "quote-translate")
      return posts.count == 2 && posts[0] !== oldPostTranslateControl
        && posts[0].currentTitle == showOriginalTitle
        && posts[1].currentTitle == showTranslationTitle
        && quotes.count == 2 && quotes[0].currentTitle == showOriginalTitle
        && quotes[1].currentTitle == showTranslationTitle
    }
    for _ in 0..<5 { try await nextNativeFrame() }
    #expect(await source.requests.count == 2)
  }

  private func post(_ id: String) -> some View {
    let owner = AccountRef(id: AccountID(userID: "local-reader"), sessionGeneration: 1)
    let row = PostRowModel(
      id: PostIdentity(postID: id), owner: owner, revision: 1,
      author: nil, text: AttributedString("本を読みました。"), createdAt: nil,
      counts: [:], media: [], quote: nil, repostedBy: nil, article: nil,
      available: true, translatable: true)
    return TimelinePostView(
      post: row, images: TranslationAppImages(),
      environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
      openMedia: { _, _ in })
  }
}

private struct FocalTranslationCopyHarness: View {
  let owner: AccountRef
  let focalID: PostIdentity
  let focalRow: PostRowModel
  let replyRow: PostRowModel
  let preferences: PreferencesModel
  let source: TranslationAppSource
  @State private var focalTranslation = PostTranslationModel()

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      TimelinePostView(
        post: focalRow, images: TranslationAppImages(),
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
        expanded: true, openMedia: { _, _ in })
      TimelinePostView(
        post: replyRow, images: TranslationAppImages(),
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
        expanded: false, openMedia: { _, _ in })
    }
    .frame(width: 350)
    .transformEnvironment(\.readingServices) {
      $0.preferences = preferences
      $0.postTranslator = source
    }
    .transformEnvironment(\.postContext) {
      $0.focalPostTranslation = FocalPostTranslation(
        owner: owner, post: focalID, model: focalTranslation)
    }
    .environment(\.scenePhase, .active)
    .environment(\.timelinePageVisible, true)
    .environment(\.locale, Locale(identifier: "en_US"))
    .task(id: focalTranslation.attempt) { await focalTranslation.run(using: source) }
  }
}

@MainActor @Observable private final class RecycledTranslationHarnessState {
  var generation = 0
}

private struct RecycledTranslationHarnessView: View {
  let row: PostRowModel
  let entry1: EntryIdentity
  let entry2: EntryIdentity
  let rowState: TimelineRowStateStore
  let preferences: PreferencesModel
  let source: TranslationAppSource
  let state: RecycledTranslationHarnessState

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 24) {
        TimelinePostView(
          post: row, images: TranslationAppImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          openMedia: { _, _ in },
          entry: entry1, child: "c1")
        TimelinePostView(
          post: row, images: TranslationAppImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          openMedia: { _, _ in },
          entry: entry2, child: "c1")
      }
      .id(state.generation)
      .frame(width: 350, alignment: .leading)
    }
    .transformEnvironment(\.readingServices) {
      $0.preferences = preferences
      $0.postTranslator = source
    }
    .transformEnvironment(\.postContext) { $0.rowState = rowState }
    .environment(\.scenePhase, .active)
    .environment(\.timelinePageVisible, true)
    .environment(\.locale, Locale(identifier: "en_US"))
  }
}
