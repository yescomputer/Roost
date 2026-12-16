import CoreGraphics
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

private actor ParityTestImages: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) throws -> LoadedImage { throw ImageLoadError.unavailable }
}

private struct NoParityWrites: PostMutationPerforming {
  func perform(_ action: PostAction, desired: Bool, post: PostIdentity, owner: AccountRef)
    async throws -> MutationOutcome
  {
    throw URLError(.unsupportedURL)
  }
}

/// Long-term parity suite comparing the shared UIKit-free `PostRowLayoutCalculator` (and, once
/// enabled in Stage 2+, the native `UICollectionViewCell`) against live SwiftUI `TimelineRowView`
/// across the full display, localization, theme, and content matrix.
///
/// Tolerance: `<= 0.5 pt` for total row height and sub-element rects.
@MainActor @Suite(.serialized) struct TimelinePostRowParityAppTests {
  private let owner = AccountRef(id: AccountID(userID: "parity-reader"), sessionGeneration: 1)
  private let tolerance: CGFloat = 0.5
  private let containerWidth: CGFloat = 393

  private struct ParityHarness {
    let window: UIWindow
    let previous: UIWindow?
    let model: TimelinePageModel
    let query: QueryIdentity
    let scope: ReadingZoomScope
    let images: ParityTestImages
    let environment: MediaEnvironment
    let preferences: PreferencesModel
    let rowState: TimelineRowStateStore
    let interactions: PostInteractionsModel

    func tearDown() {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
  }

  private func fmt(_ value: CGFloat) -> String {
    Double(value).formatted(.number.precision(.fractionLength(2)))
  }

  private func makeHarness(
    arrangement: TimelineActionArrangement = .defaultValue,
    countDisplay: CountDisplay = .compact,
    showAuthorHandle: Bool = true,
    showVerificationBadge: Bool = true
  ) async throws -> ParityHarness {
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: containerWidth, height: 932)

    let database = try await PersistenceActor.open(inMemory: true)
    let preferences = PreferencesModel(store: PreferenceStore(persistence: database))
    await preferences.loadDevice()
    preferences.setTimelineActionArrangement(arrangement)
    preferences.set(.countDisplay, value: countDisplay.rawValue)
    preferences.set(.showAuthorHandle, value: showAuthorHandle ? "on" : "off")
    preferences.set(.showVerificationBadge, value: showVerificationBadge ? "on" : "off")
    preferences.set(.automaticTranslation, value: "off")
    await preferences.flush()

    let store = TimelineStore()
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "for_you")
    let model = TimelinePageModel()
    let scope = ReadingZoomScope(owner: owner)
    let images = ParityTestImages()
    let environment = MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false)
    let rowState = TimelineRowStateStore()
    let interactions = PostInteractionsModel(
      coordinator: PostInteractionCoordinator(store: store, performer: NoParityWrites()))

    return ParityHarness(
      window: window, previous: previous, model: model, query: query, scope: scope,
      images: images, environment: environment, preferences: preferences, rowState: rowState,
      interactions: interactions)
  }

  private func makeAuthor(
    id: String = "parity-author", name: String = "Alice Lin", username: String? = "alice_lin",
    verified: Bool? = true
  ) -> UserRowModel {
    UserRowModel(
      id: UserIdentity(userID: id),
      name: name,
      username: username,
      avatar: URL(string: "https://pbs.twimg.com/profile_images/SYNTHETIC_parity.jpg"),
      bio: nil,
      followers: nil,
      following: nil,
      protected: false,
      verified: verified,
      available: true)
  }

  private func makePost(
    id: String = "parity-post",
    text: String? =
      "A steady reading rhythm makes posts comfortable to scan without crowding lines together.",
    media: [Media] = [],
    quote: QuoteRowModel? = nil,
    repostedBy: String? = nil,
    replyHandle: String? = nil,
    replyTo: PostIdentity? = nil,
    translatable: Bool? = nil,
    language: String? = nil,
    counts: [PostCount: Int] = [.replies: 4, .reposts: 19, .likes: 128, .views: 4200]
  ) -> PostRowModel {
    var post = PostRowModel(
      id: PostIdentity(postID: id),
      owner: owner,
      revision: 1,
      author: makeAuthor(),
      text: text.map { AttributedString($0) },
      createdAt: Date(timeIntervalSince1970: 1_760_000_000),
      counts: counts,
      media: media,
      quote: quote,
      repostedBy: repostedBy,
      repostedByUser: repostedBy != nil ? UserIdentity(userID: "parity-reposter") : nil,
      article: nil,
      available: true,
      viewer: [:],
      translatable: translatable,
      language: language,
      replyTo: replyTo,
      replyHandle: replyHandle)
    if repostedBy != nil { post.isRepost = true }
    return post
  }

  /// Measures a live SwiftUI `TimelineRowView` at `containerWidth`, returning its fitted total
  /// height and a map of `accessibilityIdentifier -> CGRect` in the row's local coordinate space.
  private func measureSwiftUIRow(
    row: TimelineEntryRow,
    harness: ParityHarness,
    textSize: ReadingTextSize = .medium,
    lineHeight: ReadingLineHeight = .standard,
    density: ReadingDensity = .comfortable,
    mediaSize: MediaSize = .standard,
    isRTL: Bool = false,
    appearance: AppAppearance = .light,
    composeAvailable: Bool = true
  ) -> (height: CGFloat, frames: [String: CGRect], hostView: UIView, scale: CGFloat) {
    let typography = ReadingTypography(textSize: textSize, body: 17, name: 15, metadata: 13)
    let display = ReadingDisplayScope(
      density: density,
      lineHeight: lineHeight,
      typography: typography,
      accent: Color.blue,
      pageBackground: appearance.pageBackground,
      mediaSize: mediaSize)

    let services = ReadingServicesScope(preferences: harness.preferences)
    let compose: ComposeOpener? =
      composeAvailable ? ComposeOpener(open: { _, _ in }) : nil
    let actions = ReadingPostActionsScope(
      interactions: harness.interactions,
      compose: compose)
    let context = PostContextScope(
      timelineContainerWidth: containerWidth,
      rowState: harness.rowState)

    struct RowHost: View {
      @Namespace private var namespace
      let row: TimelineEntryRow
      let owner: AccountRef
      let harness: ParityHarness
      let display: ReadingDisplayScope
      let services: ReadingServicesScope
      let actions: ReadingPostActionsScope
      let context: PostContextScope
      let isRTL: Bool
      let appearance: AppAppearance

      var body: some View {
        TimelineRowView(
          row: row,
          version: UUID(),
          focused: false,
          query: harness.query,
          account: owner,
          model: harness.model,
          renderingID: harness.model.renderingID,
          images: harness.images,
          environment: harness.environment,
          scope: harness.scope,
          zoomNamespace: namespace,
          revealedPosts: [],
          loads: [:],
          readStartedAt: nil,
          canReadEarlier: false,
          windowLoading: false,
          showsWindowGaps: false,
          reveal: { _ in },
          openMedia: { _, _, _, _, _ in }
        )
        .environment(\.readingDisplay, display)
        .environment(\.readingServices, services)
        .environment(\.postActions, actions)
        .environment(\.postContext, context)
        .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
        .environment(\.locale, Locale(identifier: "en_US"))
        .preferredColorScheme(appearance.colorScheme)
        .background(appearance.pageBackground ?? Color(uiColor: .systemBackground))
      }
    }

    let root = RowHost(
      row: row, owner: owner, harness: harness, display: display, services: services,
      actions: actions, context: context, isRTL: isRTL, appearance: appearance)
    let host = UIHostingController(rootView: root)
    host.safeAreaRegions = []
    if let scheme = appearance.colorScheme {
      host.overrideUserInterfaceStyle =
        scheme == .dark ? UIUserInterfaceStyle.dark : UIUserInterfaceStyle.light
    }
    host.view.semanticContentAttribute =
      isRTL
      ? UISemanticContentAttribute.forceRightToLeft
      : UISemanticContentAttribute.forceLeftToRight

    let container = UIViewController()
    container.view.backgroundColor = .systemBackground
    container.addChild(host)
    container.view.addSubview(host.view)
    host.didMove(toParent: container)
    harness.window.rootViewController = container
    harness.window.makeKeyAndVisible()

    let fitted = host.sizeThatFits(
      in: CGSize(width: containerWidth, height: .greatestFiniteMagnitude))
    host.view.frame = CGRect(x: 0, y: 0, width: containerWidth, height: fitted.height)
    host.view.setNeedsLayout()
    host.view.layoutIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.015))

    let finalFitted = host.sizeThatFits(
      in: CGSize(width: containerWidth, height: .greatestFiniteMagnitude))
    if abs(finalFitted.height - fitted.height) > 0.1 {
      host.view.frame = CGRect(x: 0, y: 0, width: containerWidth, height: finalFitted.height)
      host.view.setNeedsLayout()
      host.view.layoutIfNeeded()
      RunLoop.main.run(until: Date().addingTimeInterval(0.015))
    }

    var frames: [String: CGRect] = [:]
    let rootUIView: UIView = host.view
    collectAccessibilityFrames(from: rootUIView, relativeTo: rootUIView, into: &frames)
    let scale = harness.window.screen.scale
    return (finalFitted.height, frames, rootUIView, scale)
  }

  private func collectAccessibilityFrames(
    from node: Any, relativeTo root: UIView, into frames: inout [String: CGRect]
  ) {
    if let obj = node as? NSObject {
      if let ident = (obj as? any UIAccessibilityIdentification)?.accessibilityIdentifier,
        !ident.isEmpty, frames[ident] == nil
      {
        let frame: CGRect =
          if let view = obj as? UIView {
            view.convert(view.bounds, to: root)
          } else {
            root.convert(obj.accessibilityFrame, from: nil)
          }
        if !frame.isEmpty { frames[ident] = frame }
      }
      let count = obj.accessibilityElementCount()
      if count != NSNotFound && count > 0 {
        for index in 0..<count {
          if let child = obj.accessibilityElement(at: index) {
            collectAccessibilityFrames(from: child, relativeTo: root, into: &frames)
          }
        }
      }
    }
    if let view = node as? UIView {
      for subview in view.subviews {
        collectAccessibilityFrames(from: subview, relativeTo: root, into: &frames)
      }
    }
  }

  private func measureActionItems(
    post: PostRowModel,
    harness: ParityHarness,
    composeAvailable: Bool = true
  ) -> [PostRowLayout.ActionMeasurement] {
    let arrangement = harness.preferences.effectiveTimelineActionArrangement
    let resolved = PostActionBar.resolveActions(
      for: post,
      arrangement: arrangement,
      showsReply: true,
      canCompose: composeAvailable,
      canInteract: true,
      countForAction: { harness.interactions.count($0, of: post) ?? post.counts[$0.count] })
    let countStyle = harness.preferences.countDisplay
    let locale = Locale(identifier: "en_US")
    return resolved.map { item in
      let countText: String? =
        switch item {
        case .replyInteractive(_, let c):
          c.flatMap {
            $0 == 0 ? nil : ReadingCountFormat.string($0, style: countStyle, locale: locale)
          }
        case .replyCount(let c):
          c == 0 ? nil : ReadingCountFormat.string(c, style: countStyle, locale: locale)
        case .interactive(_, let c):
          c.flatMap {
            $0 == 0 ? nil : ReadingCountFormat.string($0, style: countStyle, locale: locale)
          }
        case .countOnly(_, let c):
          c == 0 ? nil : ReadingCountFormat.string(c, style: countStyle, locale: locale)
        case .views(let c):
          c == 0 ? nil : ReadingCountFormat.string(c, style: countStyle, locale: locale)
        case .share: nil
        }
      let usesBounded: Bool =
        if case .interactive = item { true } else { false }
      let minDim: CGFloat =
        usesBounded
        ? PostActionBarGeometry.boundedMinimumDimension
        : PostActionBarGeometry.swiftUIMinimumDimension
      let symbolWidth: CGFloat = 20
      let width: CGFloat =
        if let countText {
          max(
            minDim,
            symbolWidth + PostActionBarGeometry.iconTitleGap
              + PostRowFontMetrics.monospacedCountWidth(countText))
        } else {
          minDim
        }
      return PostRowLayout.ActionMeasurement(
        action: item.id,
        size: CGSize(width: width, height: minDim),
        usesBoundedControl: usesBounded)
    }
  }

  private func computeLayout(
    post: PostRowModel,
    entryID: String,
    harness: ParityHarness,
    scale: CGFloat,
    textSize: ReadingTextSize = .medium,
    lineHeight: ReadingLineHeight = .standard,
    density: ReadingDensity = .comfortable,
    mediaSize: MediaSize = .standard,
    isRTL: Bool = false,
    showFullText: Bool = false,
    composeAvailable: Bool = true
  ) -> PostRowLayout {
    let typography = ReadingTypography(textSize: textSize, body: 17, name: 15, metadata: 13)
    let stateKey = TimelineRowStateKey(
      item: .entry(EntryIdentity(query: harness.query, entryID: entryID), child: entryID),
      placement: .post(post.id))
    let translationModel = harness.rowState.translation(for: stateKey)
    let translationSnapshot = PostTranslationSnapshot.resolve(
      post: post, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: harness.preferences, translationSettings: nil, translation: translationModel)
    let mediaRatios: [CGFloat?] = post.media.map { media in
      if let w = media.width, let h = media.height, w > 0, h > 0 {
        return CGFloat(w) / CGFloat(h)
      }
      return nil
    }
    let quoteShownBody: ReadingBody? = post.quote.flatMap { quote in
      guard quote.available, let text = quote.text, !text.characters.isEmpty else { return nil }
      return ReadingBody(text: text, script: TextScript(text))
    }
    let input = PostRowLayoutInput(
      post: post,
      containerWidth: containerWidth,
      displayScale: scale,
      isRTL: isRTL,
      density: density,
      typography: typography,
      lineHeight: lineHeight,
      mediaSize: mediaSize,
      dynamicType: .large,
      verticalSizeClassCompact: false,
      showAuthorHandle: harness.preferences.showAuthorHandle,
      showVerificationBadge: harness.preferences.showVerificationBadge,
      countDisplay: harness.preferences.countDisplay,
      isPinned: false,
      isDeleting: false,
      hasPostMenu: true,
      showFullText: showFullText,
      collapseLongPosts: harness.preferences.collapseLongPosts,
      postLineLimit: harness.preferences.postLineLimit,
      showMoreTitle: String(localized: "Show more"),
      shownBody: translationSnapshot.shownBody,
      hasTranslationControls: translationSnapshot.hasTranslationControls,
      translationLineHeight: nil,
      bilingualBody: translationSnapshot.bilingualTranslatedBody,
      mediaWarningMasked: false,
      mediaWarningHeight: nil,
      mediaAspectRatios: mediaRatios,
      quoteShownBody: quoteShownBody,
      quoteHasTranslationControls: false,
      quoteBilingualBody: nil,
      quoteShowFullText: false,
      quoteMediaAllowed: true,
      quoteMediaWarningMasked: false,
      cardHeight: nil,
      actionMeasurements: measureActionItems(
        post: post, harness: harness, composeAvailable: composeAvailable),
      bookmarkRemovedVisible: false)
    return PostRowLayoutCalculator.compute(input)
  }

  private func makeEntryRow(_ post: PostRowModel, id: String, query: QueryIdentity)
    -> TimelineEntryRow
  {
    TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: id),
      pinned: false,
      children: [TimelineChildRow(id: id, content: .post(post))],
      occurrences: [])
  }

  // MARK: - Matrix Tests

  @Test(.timeLimit(.minutes(2)))
  func fiveTextSizesByThreeLineHeightsMatchSwiftUIWithinTolerance() async throws {
    let harness = try await makeHarness()
    defer { harness.tearDown() }

    let samples: [(label: String, text: String, rtl: Bool)] = [
      (
        "Latin",
        "A steady reading rhythm makes long posts comfortable to scan across every size and spacing preference.",
        false,
      ),
      (
        "CJK",
        "一段用于对照测试的中文正文，在五档字号与三档行距下核对原生行布局计算与 SwiftUI 行的总高度和正文区域位置。",
        false,
      ),
      (
        "RTL",
        "منشور عربي تجريبي للتحقق من تطابق الارتفاع ومواضع العناصر عبر جميع أحجام الخطوط وتباعد الأسطر.",
        true,
      ),
    ]

    var failures: [String] = []
    for sample in samples {
      let post = makePost(id: "size-\(sample.label)", text: sample.text, translatable: false)
      let entryID = "e-\(sample.label)"
      let row = makeEntryRow(post, id: entryID, query: harness.query)
      for textSize in ReadingTextSize.allCases {
        for lineHeight in ReadingLineHeight.allCases {
          let swiftUI = measureSwiftUIRow(
            row: row, harness: harness, textSize: textSize, lineHeight: lineHeight,
            isRTL: sample.rtl)
          let layout = computeLayout(
            post: post, entryID: entryID, harness: harness, scale: swiftUI.scale,
            textSize: textSize, lineHeight: lineHeight, isRTL: sample.rtl)
          let delta = abs(layout.totalHeight - swiftUI.height)
          if delta > tolerance {
            failures.append(
              "\(sample.label) \(textSize)/\(lineHeight): calc=\(fmt(layout.totalHeight)) swiftUI=\(fmt(swiftUI.height)) diff=\(fmt(delta))"
            )
          }
          // Verify interactive BoundedPostControl frames (vertical placement & 45 pt height)
          if let actionBarFrame = layout.actionBarFrame {
            for control in findViews(BoundedPostControl.self, in: swiftUI.hostView) {
              let actual = control.convert(control.bounds, to: swiftUI.hostView)
              let dy = abs(actual.minY - actionBarFrame.minY)
              if dy > tolerance {
                failures.append(
                  "\(sample.label) \(textSize)/\(lineHeight) \(control.accessibilityIdentifier ?? "ctrl") minY: calc=\(fmt(actionBarFrame.minY)) swiftUI=\(fmt(actual.minY)) diff=\(fmt(dy))"
                )
              }
            }
          }
        }
      }
    }
    #expect(
      failures.isEmpty,
      "Height parity mismatches (> \(tolerance) pt):\n\(failures.joined(separator: "\n"))")
  }

  @Test(.timeLimit(.minutes(2)))
  func densitiesMediaSizesHiddenHeaderAndActionArrangementsMatchSwiftUI() async throws {
    let customArrangement = try #require(
      TimelineActionArrangement(
        order: [.like, .repost, .reply, .views, .bookmark, .share], hidden: [.share]))
    let cases:
      [(
        label: String,
        density: ReadingDensity,
        mediaSize: MediaSize,
        showHandle: Bool,
        showBadge: Bool,
        arrangement: TimelineActionArrangement,
        countDisplay: CountDisplay,
        withPhoto: Bool
      )] = [
        (
          "comfortable-standard", .comfortable, .standard, true, true, .defaultValue, .compact,
          false
        ),
        ("compact-density", .compact, .standard, true, true, .defaultValue, .compact, false),
        (
          "hide-handle-badge", .comfortable, .standard, false, false, .defaultValue, .compact, false
        ),
        (
          "custom-bar-full-counts", .comfortable, .standard, true, true, customArrangement, .full,
          false
        ),
        ("standard-media", .comfortable, .standard, true, true, .defaultValue, .compact, true),
        ("compact-media", .comfortable, .compact, true, true, .defaultValue, .compact, true),
      ]

    let tallPhoto = Media(
      id: .remote("parity-tall"), kind: .image,
      previewURL: URL(string: "https://pbs.twimg.com/media/SYNTHETIC_tall.jpg")!,
      alt: "Tall photo", width: 900, height: 1800, durationMilliseconds: nil, variants: [])

    var failures: [String] = []
    for item in cases {
      let harness = try await makeHarness(
        arrangement: item.arrangement, countDisplay: item.countDisplay,
        showAuthorHandle: item.showHandle, showVerificationBadge: item.showBadge)
      defer { harness.tearDown() }

      let post = makePost(
        id: "pref-\(item.label)",
        media: item.withPhoto ? [tallPhoto] : [],
        translatable: false,
        counts: [.replies: 12, .reposts: 34, .likes: 567, .views: 8900])
      let entryID = "e-\(item.label)"
      let row = makeEntryRow(post, id: entryID, query: harness.query)
      let swiftUI = measureSwiftUIRow(
        row: row, harness: harness, density: item.density, mediaSize: item.mediaSize)
      let layout = computeLayout(
        post: post, entryID: entryID, harness: harness, scale: swiftUI.scale, density: item.density,
        mediaSize: item.mediaSize)
      let delta = abs(layout.totalHeight - swiftUI.height)
      if delta > tolerance {
        failures.append(
          "\(item.label): calc=\(fmt(layout.totalHeight)) swiftUI=\(fmt(swiftUI.height)) diff=\(fmt(delta))"
        )
      }
    }
    #expect(failures.isEmpty, "Preference parity mismatches:\n\(failures.joined(separator: "\n"))")
  }

  @Test(.timeLimit(.minutes(2)))
  func contentShapesAndSubElementRectsMatchSwiftUIWithinTolerance() async throws {
    let harness = try await makeHarness()
    defer { harness.tearDown() }

    let longText = (1...14).map {
      "Paragraph line \($0) of a long post ensuring ten-line collapse and expand toggle parity."
    }.joined(separator: "\n")

    let landscapePhoto = Media(
      id: .remote("land"), kind: .image,
      previewURL: URL(string: "https://pbs.twimg.com/media/SYNTHETIC_land.jpg")!,
      alt: "Landscape", width: 1600, height: 900, durationMilliseconds: nil, variants: [])
    let portraitPhoto = Media(
      id: .remote("port"), kind: .image,
      previewURL: URL(string: "https://pbs.twimg.com/media/SYNTHETIC_port.jpg")!,
      alt: "Portrait", width: 900, height: 1200, durationMilliseconds: nil, variants: [])
    let squarePhoto = Media(
      id: .remote("sq"), kind: .image,
      previewURL: URL(string: "https://pbs.twimg.com/media/SYNTHETIC_sq.jpg")!,
      alt: "Square", width: 1000, height: 1000, durationMilliseconds: nil, variants: [])
    let videoMedia = Media(
      id: .remote("vid"), kind: .video,
      previewURL: URL(string: "https://pbs.twimg.com/media/SYNTHETIC_vid.jpg")!,
      alt: "Video", width: 1280, height: 720, durationMilliseconds: 15_000,
      variants: [
        MediaVariant(
          url: URL(string: "https://video.twimg.com/ext_tw_video/SYNTHETIC_vid.mp4")!,
          contentType: "video/mp4", bitrate: 832_000)
      ])
    let textQuote = QuoteRowModel(
      id: PostIdentity(postID: "q-text"), author: "Bob",
      text: AttributedString("Quoted text without media."), available: true, username: "bob",
      createdAt: Date(timeIntervalSince1970: 1_760_000_000), authorAvatar: nil, media: [])
    let mediaQuote = QuoteRowModel(
      id: PostIdentity(postID: "q-media"), author: "Bob",
      text: AttributedString("Quoted text with a side thumbnail preview."), available: true,
      username: "bob", createdAt: Date(timeIntervalSince1970: 1_760_000_000), authorAvatar: nil,
      media: [landscapePhoto])

    struct ShapeCase {
      let label: String
      let post: PostRowModel
      let expanded: Bool
      let translationControls: Bool
      let bilingual: ReadingBody?
    }

    let shapes: [ShapeCase] = [
      ShapeCase(
        label: "plain", post: makePost(id: "s-plain", translatable: false), expanded: false,
        translationControls: false, bilingual: nil),
      ShapeCase(
        label: "translatable", post: makePost(id: "s-trans", translatable: true), expanded: false,
        translationControls: true, bilingual: nil),
      ShapeCase(
        label: "long-collapsed",
        post: makePost(id: "s-long-c", text: longText, translatable: false),
        expanded: false, translationControls: false, bilingual: nil),
      ShapeCase(
        label: "long-expanded", post: makePost(id: "s-long-e", text: longText, translatable: false),
        expanded: true, translationControls: false, bilingual: nil),
      ShapeCase(
        label: "repost",
        post: makePost(id: "s-repost", repostedBy: "Kenji Sato", translatable: false),
        expanded: false, translationControls: false, bilingual: nil),
      ShapeCase(
        label: "reply",
        post: makePost(
          id: "s-reply", replyHandle: "kenji", replyTo: PostIdentity(postID: "parent"),
          translatable: false),
        expanded: false, translationControls: false, bilingual: nil),
      ShapeCase(
        label: "photo-16x9",
        post: makePost(id: "s-p1", media: [landscapePhoto], translatable: false),
        expanded: false, translationControls: false, bilingual: nil),
      ShapeCase(
        label: "photo-3x4", post: makePost(id: "s-p2", media: [portraitPhoto], translatable: false),
        expanded: false, translationControls: false, bilingual: nil),
      ShapeCase(
        label: "photo-1x1", post: makePost(id: "s-p3", media: [squarePhoto], translatable: false),
        expanded: false, translationControls: false, bilingual: nil),
      ShapeCase(
        label: "carousel-3",
        post: makePost(
          id: "s-car", media: [landscapePhoto, portraitPhoto, squarePhoto], translatable: false),
        expanded: false, translationControls: false, bilingual: nil),
      ShapeCase(
        label: "video", post: makePost(id: "s-vid", media: [videoMedia], translatable: false),
        expanded: false, translationControls: false, bilingual: nil),
      ShapeCase(
        label: "quote-text", post: makePost(id: "s-qt", quote: textQuote, translatable: false),
        expanded: false, translationControls: false, bilingual: nil),
      ShapeCase(
        label: "quote-media", post: makePost(id: "s-qm", quote: mediaQuote, translatable: false),
        expanded: false, translationControls: false, bilingual: nil),
    ]

    var failures: [String] = []
    for shape in shapes {
      let entryID = "e-\(shape.label)"
      let row = makeEntryRow(shape.post, id: entryID, query: harness.query)
      if shape.expanded {
        let key = TimelineRowStateKey(
          item: .entry(row.id, child: entryID), placement: .post(shape.post.id))
        harness.rowState.setTextExpanded(true, for: key)
      }
      let swiftUI = measureSwiftUIRow(row: row, harness: harness)
      let layout = computeLayout(
        post: shape.post, entryID: entryID, harness: harness, scale: swiftUI.scale,
        showFullText: shape.expanded)
      let heightDiff = abs(layout.totalHeight - swiftUI.height)
      if heightDiff > tolerance {
        failures.append(
          "\(shape.label) height: calc=\(fmt(layout.totalHeight)) swiftUI=\(fmt(swiftUI.height)) diff=\(fmt(heightDiff))"
        )
      }

      if let bodyRect = layout.bodyRect, let actualBody = swiftUI.frames["timeline-post"] {
        let dy = abs(bodyRect.minY - actualBody.minY)
        let dh = abs(bodyRect.height - actualBody.height)
        if dy > tolerance || dh > tolerance {
          failures.append(
            "\(shape.label) bodyRect: calc=\(bodyRect) swiftUI=\(actualBody) dy=\(fmt(dy)) dh=\(fmt(dh))"
          )
        }
      }
      if let repostRect = layout.repostedByRect,
        let actualRepost = swiftUI.frames["post-reposted-by"]
      {
        let dy = abs(repostRect.minY - actualRepost.minY)
        let dh = abs(repostRect.height - actualRepost.height)
        if dy > tolerance || dh > tolerance {
          failures.append(
            "\(shape.label) repostedByRect: calc=\(repostRect) swiftUI=\(actualRepost)"
          )
        }
      }
      if let quoteRect = layout.quoteRect, let actualQuote = swiftUI.frames["view-quoted-post"] {
        let dy = abs(quoteRect.minY - actualQuote.minY)
        let dh = abs(quoteRect.height - actualQuote.height)
        if dy > tolerance || dh > tolerance {
          failures.append(
            "\(shape.label) quoteRect: calc=\(quoteRect) swiftUI=\(actualQuote)"
          )
        }
      }
    }
    // Bilingual translation case: populate embedded translation & bilingual display mode
    let bilingualHarness = try await makeHarness()
    defer { bilingualHarness.tearDown() }
    bilingualHarness.preferences.set(
      .translationDisplayMode, value: TranslationDisplayMode.bilingual.rawValue)
    bilingualHarness.preferences.set(.translationTargetLanguage, value: "en")
    await bilingualHarness.preferences.flush()
    var bilingualPost = makePost(
      id: "s-bilingual", text: "こんにちは、これはバイリンガル翻訳テストです。", translatable: true)
    bilingualPost.translation = PostTranslation(
      text: "Hello, this is a bilingual translation parity test.",
      sourceLanguage: "ja",
      destinationLanguage: "en")
    let biEntryID = "e-bilingual"
    let biRow = makeEntryRow(bilingualPost, id: biEntryID, query: bilingualHarness.query)
    let biKey = TimelineRowStateKey(
      item: .entry(biRow.id, child: biEntryID), placement: .post(bilingualPost.id))
    let biModel = bilingualHarness.rowState.translation(for: biKey)
    let asked = PostTranslationSnapshot.askedInput(
      post: bilingualPost, expanded: false, previewOnly: false, focalTranslation: nil,
      preferences: bilingualHarness.preferences, translationSettings: nil, translation: biModel)
    biModel.toggle(asked)
    let biSwiftUI = measureSwiftUIRow(row: biRow, harness: bilingualHarness)
    let biLayout = computeLayout(
      post: bilingualPost, entryID: biEntryID, harness: bilingualHarness, scale: biSwiftUI.scale)
    #expect(biLayout.bilingualLayout != nil)
    let biDiff = abs(biLayout.totalHeight - biSwiftUI.height)
    if biDiff > tolerance {
      failures.append(
        "bilingual height: calc=\(fmt(biLayout.totalHeight)) swiftUI=\(fmt(biSwiftUI.height)) diff=\(fmt(biDiff))"
      )
    }

    #expect(
      failures.isEmpty, "Content shape parity mismatches:\n\(failures.joined(separator: "\n"))")
  }

  @Test(.timeLimit(.minutes(1)))
  func lightDarkAndPaperThemeColorsMatchTokens() async throws {
    let harness = try await makeHarness()
    defer { harness.tearDown() }

    let post = makePost(id: "theme-post", text: "Theme background sampling check.")
    let row = makeEntryRow(post, id: "e-theme", query: harness.query)

    for appearance in [AppAppearance.light, .dark, .paper] {
      let measured = measureSwiftUIRow(row: row, harness: harness, appearance: appearance)
      let renderer = UIGraphicsImageRenderer(bounds: measured.hostView.bounds)
      let image = renderer.image { _ in
        measured.hostView.drawHierarchy(in: measured.hostView.bounds, afterScreenUpdates: true)
      }
      let pixel = try #require(sampleRGB(in: image, point: CGPoint(x: 4, y: 4)))
      switch appearance {
      case .light:
        #expect(pixel.r > 0.95 && pixel.g > 0.95 && pixel.b > 0.95)
      case .dark:
        #expect(pixel.r < 0.08 && pixel.g < 0.08 && pixel.b < 0.08)
      case .paper:
        // Matches AppAppearance.paper Color(red: 0.980, green: 0.965, blue: 0.933)
        #expect(abs(pixel.r - 0.980) < 0.03)
        #expect(abs(pixel.g - 0.965) < 0.03)
        #expect(abs(pixel.b - 0.933) < 0.03)
      default:
        break
      }
    }
  }

  @Test(.timeLimit(.minutes(2)))
  func liveNativeCellMatchesSwiftUIHeightSubRectsAndThemesWithinTolerance() async throws {
    let harness = try await makeHarness()
    defer { harness.tearDown() }

    let longText = (1...14).map {
      "Line \($0) of a long post verifying live native cell parity against SwiftUI."
    }.joined(separator: "\n")

    let cases:
      [(
        label: String, post: PostRowModel, textSize: ReadingTextSize, lineHeight: ReadingLineHeight,
        density: ReadingDensity, isRTL: Bool, appearance: AppAppearance, expanded: Bool
      )] = [
        (
          "plain-medium-light", makePost(id: "nc-1", translatable: false),
          .medium, .standard, .comfortable, false, .light, false
        ),
        (
          "plain-extraLarge-relaxed-dark", makePost(id: "nc-2", translatable: false),
          .extraLarge, .relaxed, .comfortable, false, .dark, false
        ),
        (
          "plain-standard-compact-paper", makePost(id: "nc-3", translatable: false),
          .standard, .compact, .compact, false, .paper, false
        ),
        (
          "repost", makePost(id: "nc-4", repostedBy: "Kenji Sato", translatable: false),
          .medium, .standard, .comfortable, false, .light, false
        ),
        (
          "reply",
          makePost(
            id: "nc-5", replyHandle: "kenji", replyTo: PostIdentity(postID: "p-0"),
            translatable: false),
          .medium, .standard, .comfortable, false, .light, false
        ),
        (
          "translatable", makePost(id: "nc-6", translatable: true),
          .medium, .standard, .comfortable, false, .light, false
        ),
        (
          "long-collapsed", makePost(id: "nc-7", text: longText, translatable: false),
          .medium, .standard, .comfortable, false, .light, false
        ),
        (
          "long-expanded", makePost(id: "nc-8", text: longText, translatable: false),
          .medium, .standard, .comfortable, false, .light, true
        ),
        (
          "rtl-arabic",
          makePost(
            id: "nc-9",
            text:
              "منشور عربي للتحقق من مطابقة الخلية الأصلية مع SwiftUI في الاتجاه من اليمين لليسار.",
            translatable: false),
          .medium, .standard, .comfortable, true, .light, false
        ),
      ]

    let controller = TimelineCollectionViewController()
    var failures: [String] = []

    for item in cases {
      let entryID = "ne-\(item.label)"
      let row = makeEntryRow(item.post, id: entryID, query: harness.query)
      if item.expanded {
        let key = TimelineRowStateKey(
          item: .entry(row.id, child: entryID), placement: .post(item.post.id))
        harness.rowState.setTextExpanded(true, for: key)
      }

      let swiftUI = measureSwiftUIRow(
        row: row, harness: harness, textSize: item.textSize, lineHeight: item.lineHeight,
        density: item.density, isRTL: item.isRTL, appearance: item.appearance)

      let typography = ReadingTypography(
        textSize: item.textSize, body: 17, name: 15, metadata: 13)
      let display = ReadingDisplayScope(
        density: item.density, lineHeight: item.lineHeight, typography: typography,
        accent: Color.blue, pageBackground: item.appearance.pageBackground)
      let services = ReadingServicesScope(preferences: harness.preferences)
      let actions = ReadingPostActionsScope(
        interactions: harness.interactions, compose: ComposeOpener(open: { _, _ in }))
      let context = PostContextScope(
        timelineContainerWidth: containerWidth, rowState: harness.rowState)
      var env = EnvironmentValues()
      env.readingDisplay = display
      env.readingServices = services
      env.postActions = actions
      env.socialActions = ReadingSocialScope()
      env.postContext = context
      env.readingAccount = ReadingAccountScope()
      env.readingDiagnostics = ReadingDiagnosticsScope()
      env.openRoute = nil
      let hostedEnv = TimelineHostedEnvironment(
        from: env,
        rowState: harness.rowState,
        pageVisible: true,
        inlinePlaybackEnabled: false,
        managedConversationRoot: nil,
        replyOrderToken: "",
        dismissPage: {})

      let namespaceHost = NamespaceHostBox()
      let deps = TimelineHostedCellDependencies(
        query: harness.query,
        account: owner,
        model: harness.model,
        renderingID: harness.model.renderingID,
        images: harness.images,
        mediaEnvironment: harness.environment,
        zoomScope: harness.scope,
        zoomNamespace: namespaceHost.namespace,
        onReveal: { _ in },
        onOpenMedia: { _, _, _, _, _ in },
        onOpenPreheatedMedia: { _, _, _, _ in },
        onOpenPublishedReply: { _ in },
        onRetryRefresh: {},
        onLoadOlder: {},
        onLoadEarlierWindow: {},
        onLoadLaterWindow: {},
        onRecordStackDepth: { _ in })

      let cell = TimelineNativePostCell(
        frame: CGRect(x: 0, y: 0, width: containerWidth, height: 100))
      cell.semanticContentAttribute =
        item.isRTL ? .forceRightToLeft : .forceLeftToRight
      if let scheme = item.appearance.colorScheme {
        cell.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
      }
      harness.window.addSubview(cell)
      defer { cell.removeFromSuperview() }

      let payload = TimelineListItemContent.RowPayload(
        row: row, version: UUID(), focused: false, revealedPosts: [], loads: [:],
        readStartedAt: nil, canReadEarlier: false, windowLoading: false, showsWindowGaps: false)
      cell.configure(
        itemID: .row(.entry(row.id)), payload: payload, dependencies: deps,
        environment: hostedEnv, controller: controller)

      let attrs = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: 0, section: 0))
      attrs.size = CGSize(width: containerWidth, height: 100)
      let fitted = cell.preferredLayoutAttributesFitting(attrs)
      cell.frame = CGRect(x: 0, y: 0, width: containerWidth, height: fitted.size.height)
      cell.setNeedsLayout()
      cell.layoutIfNeeded()

      let hDiff = abs(fitted.size.height - swiftUI.height)
      if hDiff > tolerance {
        failures.append(
          "\(item.label) native height: native=\(fmt(fitted.size.height)) swiftUI=\(fmt(swiftUI.height)) diff=\(fmt(hDiff))"
        )
      }

      // Compare live BoundedPostControl frames (post-repost, post-like, post-bookmark, post-expand)
      let swiftUIControls = Dictionary(
        uniqueKeysWithValues: findViews(BoundedPostControl.self, in: swiftUI.hostView).compactMap {
          ctrl -> (String, CGRect)? in
          guard let id = ctrl.accessibilityIdentifier, !ctrl.isHidden else { return nil }
          return (id, ctrl.convert(ctrl.bounds, to: swiftUI.hostView))
        })
      let nativeControls = Dictionary(
        uniqueKeysWithValues: findViews(BoundedPostControl.self, in: cell).compactMap {
          ctrl -> (String, CGRect)? in
          guard let id = ctrl.accessibilityIdentifier, !ctrl.isHidden else { return nil }
          return (id, ctrl.convert(ctrl.bounds, to: cell))
        })
      for (id, sRect) in swiftUIControls {
        guard let nRect = nativeControls[id] else {
          failures.append("\(item.label) missing native control \(id)")
          continue
        }
        let dy = abs(nRect.minY - sRect.minY)
        let dh = abs(nRect.height - sRect.height)
        if dy > tolerance || dh > tolerance {
          failures.append(
            "\(item.label) control \(id): native=\(nRect) swiftUI=\(sRect) dy=\(fmt(dy)) dh=\(fmt(dh))"
          )
        }
      }
    }

    #expect(
      failures.isEmpty,
      "Live native cell vs SwiftUI parity mismatches:\n\(failures.joined(separator: "\n"))")
  }

  private struct NamespaceHostBox {
    @Namespace var namespace
  }

  private func findViews<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
    let own = (view as? T).map { [$0] } ?? []
    return own + view.subviews.flatMap { findViews(type, in: $0) }
  }

  private func sampleRGB(in image: UIImage, point: CGPoint) -> (r: CGFloat, g: CGFloat, b: CGFloat)?
  {
    guard let cgImage = image.cgImage else { return nil }
    let scale = image.scale
    let px = min(cgImage.width - 1, max(0, Int((point.x * scale).rounded())))
    let py = min(cgImage.height - 1, max(0, Int((point.y * scale).rounded())))
    var data = [UInt8](repeating: 0, count: 4)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard
      let ctx = unsafe CGContext(
        data: &data, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          | CGBitmapInfo.byteOrder32Big.rawValue
      )
    else { return nil }
    ctx.draw(
      cgImage,
      in: CGRect(
        x: -CGFloat(px), y: -CGFloat(cgImage.height - 1 - py), width: CGFloat(cgImage.width),
        height: CGFloat(cgImage.height)))
    return (CGFloat(data[0]) / 255.0, CGFloat(data[1]) / 255.0, CGFloat(data[2]) / 255.0)
  }
}
