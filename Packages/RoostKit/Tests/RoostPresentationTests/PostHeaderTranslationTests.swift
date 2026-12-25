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

  @Test func numberReviewKeepsTheWarningVisibleEvenInWideRows() throws {
    var shown = RoostDomain.Translation(
      sourceRevision: "r", text: "9", detectedSource: "en", provider: "cloud")
    shown.needsNumberReview = true
    for quote in [false, true] {
      let control = try #require(
        PostHeaderTranslation.resolve(
          displayState: .translated(shown), failureReason: nil, shownTranslation: shown,
          canTranslate: true, isUsingCloudTranslation: true, locale: Locale(identifier: "en"),
          quote: quote))
      #expect(!control.fitsInHeader(lineWidth: 900, showsMenu: false, typography: .init()))
      #expect(control.action == .toggle)
    }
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

/// The action bar groups its counted actions from the leading edge at a fixed pitch and ends on
/// bookmark and share, instead of spreading four actions across the row.
struct PostActionBarPositionTests {
  @Test func countedActionsKeepTheirPitchWhateverTheWidth() throws {
    let widths: [CGFloat] = [44, 49, 52, 44]
    let trailing = [false, false, false, true]
    for width: CGFloat in [300, 360, 600] {
      let xs = try #require(
        PostActionBarGeometry.positions(widths, trailing: trailing, width: width, pitch: 60))
      #expect(xs[0] == 0 && xs[1] == 60 && xs[2] == 120)
      #expect(xs[3] == width - 44)
    }
  }

  @Test func aNarrowRowNarrowsThePitchWithoutOverlapping() throws {
    let widths: [CGFloat] = [44, 70, 70, 44, 44]
    let trailing = [false, false, false, true, true]
    let xs = try #require(
      PostActionBarGeometry.positions(widths, trailing: trailing, width: 300, pitch: 60))
    for index in 0..<2 { #expect(xs[index] + widths[index] + 8 <= xs[index + 1] + 0.001) }
    #expect(xs[2] + widths[2] + 8 <= xs[3] + 0.001)
    #expect(xs[4] == 300 - 44 && xs[3] == 300 - 88)
    // Too narrow for the natural widths: the bar's fallbacks take over.
    #expect(
      PostActionBarGeometry.positions(widths, trailing: trailing, width: 280, pitch: 60) == nil)
  }

  /// A widely read post on a 402 pt phone: 348, 1.2万, 12万, 128万 and 1.2万 beside their symbols
  /// in a 314 pt row, where the usual 8 pt gaps would scroll the bookmark out of sight.
  @Test func fiveCountsCloseUpBeforeTheyOverflow() throws {
    let widths: [CGFloat] = [49, 62, 54, 66, 55]
    let trailing = [false, false, false, false, true]
    let xs = try #require(
      PostActionBarGeometry.positions(widths, trailing: trailing, width: 314, pitch: 60))
    for index in 0..<4 { #expect(xs[index] + widths[index] + 4 <= xs[index + 1] + 0.001) }
    #expect(xs[4] == CGFloat(259))
    #expect(
      PostActionBarGeometry.positions(widths, trailing: trailing, width: 287, pitch: 60) == nil)
  }

  @Test func shortCountsDropTheDecimalAndNeverShortenFullNumbers() {
    let zh = Locale(identifier: "zh-Hans")
    let en = Locale(identifier: "en")
    #expect(ReadingCountFormat.string(12_300, style: .compact, locale: zh) == "1.2万")
    #expect(ReadingCountFormat.short(12_300, style: .compact, locale: zh) == "1万")
    #expect(ReadingCountFormat.short(1_240, style: .compact, locale: en) == "1K")
    #expect(ReadingCountFormat.short(348, style: .compact, locale: en) == "348")
    #expect(ReadingCountFormat.short(12_300, style: .full, locale: en) == "12,300")
  }

  @Test func viewsShowByDefaultAndShareStaysHidden() {
    #expect(
      TimelineActionArrangement.defaultValue.visibleActions == [
        .reply, .repost, .like, .bookmark, .views,
      ])
    #expect(PreferenceKey.showViews.descriptor.defaultValue == "on")
  }
}
