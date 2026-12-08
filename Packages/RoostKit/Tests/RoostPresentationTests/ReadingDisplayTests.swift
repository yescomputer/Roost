import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostProtocol
import Testing

@testable import RoostUI

@MainActor struct ReadingDisplayTests {
  @Test func accountRegionsLocalizeRecognizedNamesAndPreserveFreeText() {
    let chinese = Locale(identifier: "zh_Hans_CN")
    #expect(ProfileRegionFormat.name("United States", locale: chinese) == "美国")
    #expect(ProfileRegionFormat.name("US", locale: chinese) == "美国")
    #expect(ProfileRegionFormat.name("us", locale: Locale(identifier: "en_US")) == "United States")
    #expect(ProfileRegionFormat.name("上海 · Oslo", locale: chinese) == "上海 · Oslo")
    #expect(
      ProfileRegionFormat.name("SYNTHETIC unknown region", locale: chinese)
        == "SYNTHETIC unknown region")
  }
  @Test func birthdayUsesLocalizedCivilDateAndRejectsInvalidDays() {
    #expect(
      ReadingDateFormat.birthday(
        year: 2006, month: 7, day: 6, locale: Locale(identifier: "zh_Hans_CN")) == "2006年7月6日")
    #expect(
      ReadingDateFormat.birthday(year: 2006, month: 7, day: 6, locale: Locale(identifier: "en_US"))
        == "Jul 6, 2006")
    #expect(
      ReadingDateFormat.birthday(year: 2000, month: 2, day: 29, locale: Locale(identifier: "en_US"))
        == "Feb 29, 2000")
    #expect(ReadingDateFormat.birthday(year: 2001, month: 2, day: 29) == nil)
  }
  @Test func readingChoicesRestoreTransferAndResetTogether() async throws {
    let store = PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true))
    let model = PreferencesModel(store: store)
    await model.loadDevice()
    #expect(
      model.readingDensity == .comfortable && model.collapseLongPosts && model.postLineLimit == 10)
    model.set(.readingDensity, value: "compact")
    model.set(.collapseLongPosts, value: "off")
    model.set(.postLineLimit, value: "17")
    await model.flush()
    let restored = PreferencesModel(store: store)
    await restored.loadDevice()
    #expect(
      restored.readingDensity == .compact && !restored.collapseLongPosts
        && restored.postLineLimit == 17)
    let snapshot = try restored.transferSnapshot()
    let portable = try PreferenceTransfer.decode(PreferenceTransfer.encode(snapshot))
    #expect(portable.values[.readingDensity] == "compact")
    #expect(portable.values[.collapseLongPosts] == "off")
    #expect(portable.values[.postLineLimit] == "17")
    let defaults = Dictionary(
      uniqueKeysWithValues: PreferenceGroup.postDisplay.keys.map { ($0, $0.defaultValue) })
    _ = try await restored.applyTransfer(defaults, expected: snapshot, owner: nil)
    #expect(
      restored.readingDensity == .comfortable && restored.collapseLongPosts
        && restored.postLineLimit == 10)
    for value in ["2", "31", "-1", "0", "3.0", "03", "garbage"] {
      restored.set(.postLineLimit, value: value)
    }
    await restored.flush()
    #expect(restored.postLineLimit == 10)
    #expect(PreferenceKey.postLineLimit.accepts("3") && PreferenceKey.postLineLimit.accepts("30"))
  }
  @Test func fullTextAlwaysWinsOverTheConfiguredFoldLimit() {
    let collapsed = PostBodyLayout(
      collapse: true, lines: 17, expanded: false, history: false, accessibility: false)
    #expect(collapsed.lineLimit(revealed: false) == 17)
    #expect(collapsed.lineLimit(revealed: true) == nil)
    for layout in [
      PostBodyLayout(
        collapse: false, lines: 3, expanded: false, history: false, accessibility: false),
      PostBodyLayout(
        collapse: true, lines: 3, expanded: true, history: false, accessibility: false),
      PostBodyLayout(
        collapse: true, lines: 3, expanded: false, history: true, accessibility: false),
      PostBodyLayout(
        collapse: true, lines: 3, expanded: false, history: false, accessibility: true),
    ] {
      #expect(!layout.canCollapse && layout.lineLimit(revealed: false) == nil)
    }
  }

  @Test func quoteBodyLayoutClampsIndependentlyAndDisablesCollapseAtAccessibilitySizes() {
    let normal = QuoteBodyLayout(previewOnly: false, history: false, accessibility: false)
    #expect(normal.canCollapse && normal.canToggleInPlace)
    #expect(normal.lineLimit(revealed: false) == QuoteBodyLayout.defaultLineLimit)
    #expect(normal.lineLimit(revealed: true) == nil)

    let preview = QuoteBodyLayout(previewOnly: true, history: false, accessibility: false)
    #expect(preview.canCollapse && !preview.canToggleInPlace)
    #expect(preview.lineLimit(revealed: false) == QuoteBodyLayout.defaultLineLimit)

    let history = QuoteBodyLayout(previewOnly: false, history: true, accessibility: false)
    #expect(history.canCollapse && !history.canToggleInPlace)

    let accessibility = QuoteBodyLayout(previewOnly: false, history: false, accessibility: true)
    #expect(!accessibility.canCollapse && !accessibility.canToggleInPlace)
    #expect(accessibility.lineLimit(revealed: false) == nil)
  }
  @Test func densityChangesSpacingWithoutChangingTheDefaultGeometry() {
    let compact = ReadingLayout(.compact)
    let comfortable = ReadingLayout(.comfortable)
    let spacious = ReadingLayout(.spacious)
    #expect(
      comfortable.rowTop == ReadingStyle.rowTop && comfortable.rowBottom == ReadingStyle.rowBottom)
    #expect(
      comfortable.columnSpacing == ReadingStyle.columnSpacing
        && comfortable.componentSpacing == ReadingStyle.componentSpacing)
    #expect(compact.rowTop < comfortable.rowTop && comfortable.rowTop < spacious.rowTop)
    #expect(
      compact.componentSpacing < comfortable.componentSpacing
        && comfortable.componentSpacing < spacious.componentSpacing)
  }
  @Test func perVideoQualityDoesNotChangeOtherAttachmentsOrAnotherGallery() {
    func video(_ id: String) -> Media {
      Media(
        id: .remote(id), kind: .video, previewURL: nil, alt: nil, width: nil, height: nil,
        durationMilliseconds: nil, variants: [])
    }
    let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-quality"), sessionGeneration: 1)
    let first = video("first")
    let second = video("second")
    let gallery = GalleryItem(media: first, owner: owner, collection: [first, second])
    #expect(gallery.playbackQuality(fallback: .high) == .high)
    gallery.selectQuality(.low)
    gallery.move(by: 1)
    #expect(gallery.playbackQuality(fallback: .high) == .high)
    gallery.selectQuality(.standard)
    gallery.move(by: -1)
    #expect(gallery.playbackQuality(fallback: .high) == .low)
    let reopened = GalleryItem(media: first, owner: owner, collection: [first, second])
    #expect(reopened.playbackQuality(fallback: .auto) == .auto)
  }

  @Test func actionBarColumnsKeepEdgesAndNeighboursStillWhileCountsGrow() throws {
    let width: CGFloat = 343
    // Reply, repost, like, bookmark and share at their natural widths.
    let widths: [CGFloat] = [45, 60, 58, 45, 44]
    let xs = try #require(PostActionBarLayout.columns(widths, width: width, last: 44))
    #expect(xs.first == 0)
    #expect(abs((xs.last ?? 0) + 44 - width) < 0.001)
    // The like count gains a digit: no other action moves.
    var grown = widths
    grown[2] = 66
    let moved = try #require(PostActionBarLayout.columns(grown, width: width, last: 44))
    for index in [0, 1, 3, 4] { #expect(abs(moved[index] - xs[index]) < 1) }
    // An action too wide for its column falls back to an even spread from edge to edge.
    let crowded: [CGFloat] = [45, 72, 72, 72, 44]
    #expect(PostActionBarLayout.columns(crowded, width: width, last: 44) == nil)
    let spread = PostActionBarLayout.spread(crowded, width: width)
    #expect(spread.first == 0 && abs((spread.last ?? 0) + 44 - width) < 0.001)
  }

  @Test func textSizesKeepTheirAnchorsAndScaleNameAndMetadataTogether() {
    let sizes = ReadingTextSize.allCases.map {
      ReadingTypography(textSize: $0, body: 17, name: 15, metadata: 13)
    }
    #expect(sizes.map(\.bodySize) == [17, 19, 20, 21, 22])
    #expect(sizes.map(\.detailSize) == [20, 22, 24, 25, 26])
    #expect(zip(sizes, sizes.dropFirst()).allSatisfy { $0.nameSize <= $1.nameSize })
    #expect(sizes.allSatisfy { $0.metadataSize < $0.nameSize && $0.nameSize < $0.bodySize })
    // One Dynamic Type source: an accessibility body size scales once, not twice.
    #expect(ReadingTypography(textSize: .standard, body: 28, name: 24, metadata: 21).bodySize == 28)
  }

  @Test func lineSpacingFollowsTheChoiceTheScriptAndArticles() {
    #expect(ReadingLineHeight.isCJKDominant("今天的天气很好，我们去公园散步吧。"))
    #expect(!ReadingLineHeight.isCJKDominant("A walk by the river 河"))
    #expect(ReadingLineHeight.isCJKDominant("Roost 是一个无广告的阅读客户端"))
    let latin = ReadingLineHeight.allCases.map { $0.spacing(size: 17, text: "Hello there") }
    #expect(latin == latin.sorted() && Set(latin).count == 3)
    let chinese = ReadingLineHeight.standard.spacing(size: 17, text: "中文排版")
    #expect(chinese > ReadingLineHeight.standard.spacing(size: 17, text: "Latin"))
    #expect(
      ReadingLineHeight.standard.spacing(size: 20, text: "Latin", article: true)
        > ReadingLineHeight.standard.spacing(size: 20, text: "Latin"))
    #expect(ReadingLineHeight.allCases.allSatisfy { $0.spacing(size: 17, text: "") >= 0 })
  }

  @Test func onlyPostTimelinesStandInWithSkeletonRows() {
    #expect(TimelineSkeleton.shows(.home) && TimelineSkeleton.shows(.list))
    #expect(!TimelineSkeleton.shows(.userDirectory) && !TimelineSkeleton.shows(.listMembers))
    #expect(TimelineSkeleton.delay == .milliseconds(200))
  }
}
