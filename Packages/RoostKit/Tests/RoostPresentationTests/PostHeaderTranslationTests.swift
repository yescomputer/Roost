import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

/// A row's translation control sits on its header line, so a translated row is a line shorter;
/// a line too narrow for it, or an accessibility size, keeps the translation line.
@MainActor struct PostHeaderTranslationTests {
  private static let owner = AccountRef(
    id: AccountID(userID: "SYNTHETIC-owner"), sessionGeneration: 1)
  private static let shown = RoostDomain.Translation(
    sourceRevision: "r", text: "Translated", detectedSource: "en",
    provider: RoostDomain.Translation.xProvider)

  private static func control(_ state: PostTranslationState, failure: PostTranslationError? = nil)
    -> PostHeaderTranslation?
  {
    PostHeaderTranslation.resolve(
      displayState: state, failureReason: failure,
      shownTranslation: state == .translated(shown) ? shown : nil, canTranslate: true,
      isUsingCloudTranslation: false, locale: Locale(identifier: "en"))
  }

  @Test func eachStateHasOneShortControl() throws {
    let original = try #require(Self.control(.translated(Self.shown)))
    #expect(original.action == .toggle && original.identifier == "preview-translate")
    // VoiceOver still names the source the line no longer shows.
    #expect(original.accessibilityLabel.contains("X"))
    #expect(Self.control(.idle)?.action == .toggle)
    #expect(Self.control(.translating)?.action == nil)
    let retry = try #require(Self.control(.failed, failure: .network))
    #expect(retry.action == .retry && retry.failed && retry.symbol == NoticeTone.failure.symbol)
    #expect(retry.accessibilityValue != nil)
    #expect(Self.control(.failed, failure: .missingAPIKey)?.action == .settings)
    #expect(Self.control(.unavailable)?.failed == true)
  }

  @Test func theControlFitsAPhoneRowButNotAnAccessibilityOrNarrowOne() throws {
    let control = try #require(Self.control(.translated(Self.shown)))
    let typography = ReadingTypography()
    #expect(control.fitsInHeader(lineWidth: 300, showsMenu: true, typography: typography))
    #expect(
      !control.fitsInHeader(
        lineWidth: 300, showsMenu: true, typography: typography, accessibilitySize: true))
    #expect(!control.fitsInHeader(lineWidth: 140, showsMenu: true, typography: typography))
  }

  @Test func aTranslatedRowIsALineShorterWithTheControlOnItsHeader() throws {
    let translated = try #require(Self.control(.translated(Self.shown)))
    let inline = Self.layout(width: 402, header: translated)
    #expect(inline.translationInHeader)
    #expect(inline.translationLayoutRect == nil)
    #expect(inline.totalHeight == Self.layout(width: 402, header: nil, controls: false).totalHeight)
    // Too narrow for the name, the time and the control: the line of its own comes back.
    let narrow = Self.layout(width: 200, header: translated)
    #expect(!narrow.translationInHeader)
    #expect(narrow.translationLayoutRect != nil)
    #expect(
      narrow.totalHeight > Self.layout(width: 200, header: nil, controls: false).totalHeight)
  }

  private static func layout(
    width: CGFloat, header: PostHeaderTranslation?, controls: Bool = true
  ) -> PostRowLayout {
    let post = PostRowModel(
      id: PostIdentity(postID: "SYNTHETIC-post"), owner: owner, revision: 1,
      author: UserRowModel(
        id: UserIdentity(userID: "SYNTHETIC-author"), name: "Reuters", username: "Reuters",
        avatar: nil, bio: nil, followers: nil, following: nil, verified: true, available: true),
      text: AttributedString("A post"), createdAt: .now, counts: [:], media: [], quote: nil,
      repostedBy: nil, article: nil, available: true, translatable: true)
    let input = PostRowLayoutInput(
      post: post, containerWidth: width, displayScale: 3, isRTL: false, density: .comfortable,
      typography: ReadingTypography(), lineHeight: .standard, mediaSize: .standard,
      verticalSizeClassCompact: false, showAuthorHandle: true, showVerificationBadge: true,
      showsReplyingTo: false, countDisplay: .compact, isPinned: false, isDeleting: false,
      hasPostMenu: true, showFullText: false, collapseLongPosts: true, postLineLimit: 8,
      showMoreTitle: "Show more", shownBody: post.readingBody, hasTranslationControls: controls,
      headerTranslation: controls ? header : nil, translationLineHeight: nil, bilingualBody: nil,
      mediaWarningMasked: false, mediaAllowed: false, mediaWarningHeight: nil,
      mediaAspectRatios: [], quoteShownBody: nil, quoteHasTranslationControls: false,
      quoteHeaderTranslation: nil, quoteTranslationHasAction: false, quoteBilingualBody: nil,
      quoteShowFullText: false, quoteMediaAllowed: false, quoteMediaWarningMasked: false,
      cardHeight: nil, actionMeasurements: [], bookmarkRemovedVisible: false)
    return PostRowLayoutCalculator.compute(input)
  }
}
