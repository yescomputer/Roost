import CoreGraphics
import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostPlatform
import RoostSynthetic
import RoostText
import SwiftUI
import Testing

@testable import RoostUI

@MainActor struct TimelinePostRowLayoutTests {
  private let owner = AccountRef(id: AccountID(userID: "layout-test-owner"), sessionGeneration: 1)

  private var homeQuery: QueryIdentity {
    QueryIdentity(account: owner.id, timeline: .home, sort: "for_you")
  }

  private func makeAuthor(
    id: String = "author-1", name: String = "Alice Lin", username: String? = "alice_lin",
    verified: Bool? = true
  ) -> UserRowModel {
    UserRowModel(
      id: UserIdentity(userID: id),
      name: name,
      username: username,
      avatar: URL(string: "https://pbs.twimg.com/profile_images/SYNTHETIC_avatar.jpg"),
      bio: nil,
      followers: nil,
      following: nil,
      protected: false,
      verified: verified,
      available: true)
  }

  private func makePost(
    id: String = "post-1",
    text: String? = "Hello timeline layout test with standard text.",
    media: [Media] = [],
    quote: QuoteRowModel? = nil,
    card: PostCard? = nil,
    repostedBy: String? = nil,
    replyHandle: String? = nil,
    replyTo: PostIdentity? = nil,
    article: ArticlePreview? = nil,
    disclosure: ContentDisclosure? = nil,
    filtered: FilterNotice? = nil,
    editHistory: PostEditHistory? = nil,
    available: Bool = true,
    readOnlyHistory: Bool = false
  ) -> PostRowModel {
    var post = PostRowModel(
      id: PostIdentity(postID: id),
      owner: owner,
      revision: 1,
      author: makeAuthor(),
      text: text.map { AttributedString($0) },
      createdAt: Date(timeIntervalSince1970: 1_760_000_000),
      counts: [.replies: 3, .reposts: 12, .likes: 48, .views: 1500],
      media: media,
      quote: quote,
      repostedBy: repostedBy,
      repostedByUser: repostedBy != nil ? UserIdentity(userID: "reposter-1") : nil,
      article: article,
      available: available,
      viewer: [:],
      card: card,
      filtered: filtered,
      replyTo: replyTo,
      replyHandle: replyHandle,
      editHistory: editHistory,
      disclosure: disclosure,
      readOnlyHistory: readOnlyHistory)
    if repostedBy != nil { post.isRepost = true }
    return post
  }

  private func standardActions() -> [PostRowLayout.ActionMeasurement] {
    [
      .init(action: .reply, size: CGSize(width: 44, height: 44), usesBoundedControl: false),
      .init(action: .repost, size: CGSize(width: 52, height: 45), usesBoundedControl: true),
      .init(action: .like, size: CGSize(width: 54, height: 45), usesBoundedControl: true),
      .init(action: .bookmark, size: CGSize(width: 45, height: 45), usesBoundedControl: true),
    ]
  }

  private func makeLayoutInput(
    post: PostRowModel,
    containerWidth: CGFloat = 393,
    displayScale: CGFloat = 3,
    isRTL: Bool = false,
    density: ReadingDensity = .comfortable,
    textSize: ReadingTextSize = .medium,
    lineHeight: ReadingLineHeight = .standard,
    mediaSize: MediaSize = .standard,
    verticalSizeClassCompact: Bool = false,
    showAuthorHandle: Bool = true,
    showVerificationBadge: Bool = true,
    countDisplay: CountDisplay = .compact,
    isPinned: Bool = false,
    isDeleting: Bool = false,
    hasPostMenu: Bool = true,
    showFullText: Bool = false,
    collapseLongPosts: Bool = true,
    postLineLimit: Int = PostLineLimit.defaultValue,
    hasTranslationControls: Bool = false,
    bilingualBody: ReadingBody? = nil,
    mediaWarningMasked: Bool = false,
    quoteShowFullText: Bool = false,
    quoteHasTranslationControls: Bool = false,
    quoteBilingualBody: ReadingBody? = nil,
    cardHeight: CGFloat? = nil,
    actions: [PostRowLayout.ActionMeasurement]? = nil,
    bookmarkRemovedVisible: Bool = false
  ) -> PostRowLayoutInput {
    let typography = ReadingTypography(textSize: textSize, body: 17, name: 15, metadata: 13)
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
    return PostRowLayoutInput(
      post: post,
      containerWidth: containerWidth,
      displayScale: displayScale,
      isRTL: isRTL,
      density: density,
      typography: typography,
      lineHeight: lineHeight,
      mediaSize: mediaSize,
      dynamicType: .large,
      verticalSizeClassCompact: verticalSizeClassCompact,
      showAuthorHandle: showAuthorHandle,
      showVerificationBadge: showVerificationBadge,
      countDisplay: countDisplay,
      isPinned: isPinned,
      isDeleting: isDeleting,
      hasPostMenu: hasPostMenu,
      showFullText: showFullText,
      collapseLongPosts: collapseLongPosts,
      postLineLimit: postLineLimit,
      showMoreTitle: "Show more",
      shownBody: post.readingBody,
      hasTranslationControls: hasTranslationControls,
      translationLineHeight: nil,
      bilingualBody: bilingualBody,
      mediaWarningMasked: mediaWarningMasked,
      mediaAllowed: true,
      mediaWarningHeight: nil,
      mediaAspectRatios: mediaRatios,
      quoteShownBody: quoteShownBody,
      quoteHasTranslationControls: quoteHasTranslationControls,
      quoteTranslationHasAction: quoteHasTranslationControls,
      quoteBilingualBody: quoteBilingualBody,
      quoteShowFullText: quoteShowFullText,
      quoteMediaAllowed: true,
      quoteMediaWarningMasked: false,
      cardHeight: cardHeight,
      actionMeasurements: actions ?? standardActions(),
      bookmarkRemovedVisible: bookmarkRemovedVisible)
  }

  // MARK: - Eligibility Classification

  @Test func eligibilityClassifiesStandardAndAllExclusionReasons() throws {
    let plainPost = makePost()
    let plainRow = makeRow(entry: "e1", query: homeQuery, post: plainPost)

    #expect(
      TimelineNativeRowEligibility.classify(row: plainRow, query: homeQuery)
        == (.nativePost, .eligible))

    // Accessibility Dynamic Type flips to hosted
    #expect(
      TimelineNativeRowEligibility.classify(
        row: plainRow, query: homeQuery, isAccessibilitySize: true
      ) == (.hosted, .accessibilityDynamicType))

    // Non-full section & media grid
    #expect(
      TimelineNativeRowEligibility.classify(
        row: plainRow, query: homeQuery, section: .articleHeader(focalChildIndex: 0)
      ) == (.hosted, .nonFullSection))
    #expect(
      TimelineNativeRowEligibility.classify(row: plainRow, query: homeQuery, mediaGrid: true)
        == (.hosted, .mediaGrid))

    // Thread module (multiple children)
    let threadRow = TimelineEntryRow(
      id: EntryIdentity(query: homeQuery, entryID: "thread-1"),
      pinned: false,
      children: [
        TimelineChildRow(id: "c1", content: .post(plainPost)),
        TimelineChildRow(id: "c2", content: .post(makePost(id: "post-2"))),
      ],
      occurrences: [])
    #expect(
      TimelineNativeRowEligibility.classify(row: threadRow, query: homeQuery)
        == (.hosted, .multipleChildren))

    // Module title / connectsPeople footer
    let titledRow = TimelineEntryRow(
      id: EntryIdentity(query: homeQuery, entryID: "titled"),
      pinned: false,
      children: [TimelineChildRow(id: "c1", content: .post(plainPost))],
      occurrences: [],
      moduleTitle: "Recommended")
    #expect(
      TimelineNativeRowEligibility.classify(row: titledRow, query: homeQuery)
        == (.hosted, .moduleHeaderOrFooter))

    // Window gap
    let gapRow = TimelineEntryRow(
      id: EntryIdentity(query: homeQuery, entryID: "gap"),
      pinned: false,
      children: [TimelineChildRow(id: "c1", content: .post(plainPost))],
      occurrences: [],
      windowGaps: ["c1"])
    #expect(
      TimelineNativeRowEligibility.classify(row: gapRow, query: homeQuery, showsWindowGaps: true)
        == (.hosted, .windowGap))
    #expect(
      TimelineNativeRowEligibility.classify(row: gapRow, query: homeQuery, showsWindowGaps: false)
        == (.nativePost, .eligible))

    // Non-post child
    let labelRow = TimelineEntryRow(
      id: EntryIdentity(query: homeQuery, entryID: "label"),
      pinned: false,
      children: [TimelineChildRow(id: "c1", content: .label("End of timeline"))],
      occurrences: [])
    #expect(
      TimelineNativeRowEligibility.classify(row: labelRow, query: homeQuery)
        == (.hosted, .nonPostChild))

    // Unavailable post
    let unavailableRow = makeRow(
      entry: "u1", query: homeQuery, post: makePost(available: false))
    #expect(
      TimelineNativeRowEligibility.classify(row: unavailableRow, query: homeQuery)
        == (.hosted, .unavailablePost))

    // Read-only history
    let historyRow = makeRow(
      entry: "h1", query: homeQuery, post: makePost(readOnlyHistory: true))
    #expect(
      TimelineNativeRowEligibility.classify(row: historyRow, query: homeQuery)
        == (.hosted, .readOnlyHistory))

    // Detail focal post stays hosted; replies on the same detail page go native
    let detailQuery = QueryIdentity(account: owner.id, timeline: .post, owner: "post-1")
    #expect(
      TimelineNativeRowEligibility.classify(row: plainRow, query: detailQuery)
        == (.hosted, .detailFocalPost))
    let replyRow = makeRow(entry: "r1", query: detailQuery, post: makePost(id: "reply-9"))
    #expect(
      TimelineNativeRowEligibility.classify(row: replyRow, query: detailQuery)
        == (.nativePost, .eligible))

    // Filtered collapsed flips to native once revealed
    let filteredRow = makeRow(
      entry: "f1", query: homeQuery,
      post: makePost(
        id: "filtered-1",
        filtered: FilterNotice(rule: "mute", source: "keyword", summary: "Muted word")))
    #expect(
      TimelineNativeRowEligibility.classify(row: filteredRow, query: homeQuery)
        == (.hosted, .filteredCollapsed))
    #expect(
      TimelineNativeRowEligibility.classify(
        row: filteredRow, query: homeQuery, revealedPosts: ["filtered-1"]
      ) == (.nativePost, .eligible))

    // Article, disclosure, edit history action, active For You feedback controls
    let articleRow = makeRow(
      entry: "a1", query: homeQuery,
      post: makePost(
        article: ArticlePreview(id: "art-1", title: "Long essay", preview: "Summary")))
    #expect(
      TimelineNativeRowEligibility.classify(row: articleRow, query: homeQuery)
        == (.hosted, .article))

    let disclosureRow = makeRow(
      entry: "d1", query: homeQuery,
      post: makePost(
        disclosure: ContentDisclosure(
          paidPromotion: false, aiGeneratedMedia: true, aiDetectionSource: "UserDeclared")))
    #expect(
      TimelineNativeRowEligibility.classify(row: disclosureRow, query: homeQuery)
        == (.hosted, .disclosure))

    let history = try #require(
      PostEditHistory(
        versions: [PostIdentity(postID: "post-0"), PostIdentity(postID: "post-1")],
        containing: PostIdentity(postID: "post-1")))
    let editedRow = makeRow(
      entry: "ed1", query: homeQuery,
      post: makePost(editHistory: history))
    #expect(
      TimelineNativeRowEligibility.classify(
        row: editedRow, query: homeQuery, editHistoryAvailable: true
      ) == (.hosted, .editHistoryAction))
    #expect(
      TimelineNativeRowEligibility.classify(
        row: editedRow, query: homeQuery, editHistoryAvailable: false
      ) == (.nativePost, .eligible))

    #expect(
      TimelineNativeRowEligibility.classify(
        row: plainRow, query: homeQuery, hasActiveFeedbackControls: true
      ) == (.hosted, .recommendationFeedbackControls))

    // Cards: poll, audioSpace, broadcast stay hosted; summary/summaryLargeImage respect capabilities
    let pollCard = PostCard(
      kind: .poll, url: URL(string: "https://x.com/i/status/1")!, title: nil, summary: nil,
      image: nil,
      poll: PostPoll(
        id: "poll-1", choices: [PostPoll.Choice(id: "choice1", label: "Yes", votes: 1)]))
    #expect(
      TimelineNativeRowEligibility.classify(
        row: makeRow(entry: "p1", query: homeQuery, post: makePost(card: pollCard)),
        query: homeQuery
      ) == (.hosted, .pollCard))

    let spaceCard = PostCard(
      kind: .audioSpace, url: URL(string: "https://x.com/i/spaces/1")!, title: "Space",
      summary: nil, image: nil, targetID: "1")
    #expect(
      TimelineNativeRowEligibility.classify(
        row: makeRow(entry: "s1", query: homeQuery, post: makePost(card: spaceCard)),
        query: homeQuery
      ) == (.hosted, .unsupportedCard))

    let summaryCard = PostCard(
      kind: .summary, url: URL(string: "https://example.invalid/a")!, title: "Title",
      summary: "Summary", image: nil)
    let cardRow = makeRow(entry: "c1", query: homeQuery, post: makePost(card: summaryCard))
    #expect(
      TimelineNativeRowEligibility.classify(
        row: cardRow, query: homeQuery, capabilities: .textOnly
      ) == (.hosted, .linkCardUnsupported))
    #expect(
      TimelineNativeRowEligibility.classify(
        row: cardRow, query: homeQuery, capabilities: .full
      ) == (.nativePost, .eligible))

    // Media & Quote capability gates + media attribution exclusion
    let photo = Media(
      id: .remote("m1"), kind: .image,
      previewURL: URL(string: "https://pbs.twimg.com/media/SYNTHETIC_m1.jpg")!,
      alt: "Photo", width: 1200, height: 800, durationMilliseconds: nil, variants: [])
    let mediaRow = makeRow(entry: "m1", query: homeQuery, post: makePost(media: [photo]))
    #expect(
      TimelineNativeRowEligibility.classify(
        row: mediaRow, query: homeQuery, capabilities: .textOnly
      ) == (.hosted, .mediaUnsupported))
    #expect(
      TimelineNativeRowEligibility.classify(
        row: mediaRow, query: homeQuery, capabilities: .full
      ) == (.nativePost, .eligible))

    let taggedUser = try #require(
      MediaTaggedUser(user: UserIdentity(userID: "u9"), name: "Tagged", username: "tagged"))
    let taggedPhoto = Media(
      id: .remote("m1-tagged"), kind: .image,
      previewURL: URL(string: "https://pbs.twimg.com/media/SYNTHETIC_m1.jpg")!,
      alt: "Photo", width: 1200, height: 800, durationMilliseconds: nil, variants: [],
      taggedUsers: [taggedUser])
    let taggedRow = makeRow(entry: "mt1", query: homeQuery, post: makePost(media: [taggedPhoto]))
    #expect(
      TimelineNativeRowEligibility.classify(
        row: taggedRow, query: homeQuery, capabilities: .full
      ) == (.hosted, .mediaAttribution))

    let quote = QuoteRowModel(
      id: PostIdentity(postID: "q1"), author: "Bob", text: AttributedString("Quoted"),
      available: true, username: "bob", createdAt: nil, authorAvatar: nil, media: [])
    let quoteRow = makeRow(entry: "q1", query: homeQuery, post: makePost(quote: quote))
    #expect(
      TimelineNativeRowEligibility.classify(
        row: quoteRow, query: homeQuery, capabilities: .textOnly
      ) == (.hosted, .quoteUnsupported))
    #expect(
      TimelineNativeRowEligibility.classify(
        row: quoteRow, query: homeQuery, capabilities: .full
      ) == (.nativePost, .eligible))
  }

  @Test func eligibilityCoverageOnBenchmarkAndSyntheticHomeFeed() async throws {
    // 1. 280-row benchmark timeline
    let store = TimelineStore()
    let benchQuery = QueryIdentity(account: owner.id, timeline: .home, sort: "for_you")
    let binding = try await store.bind(slotID: UUID(), query: benchQuery, account: owner)
    let (entries, delta) = SyntheticScrollBenchmark.makeEntries(query: benchQuery)
    let batch = NormalizedBatch(
      entities: delta,
      patch: TimelinePatch(
        query: benchQuery, direction: .refresh, instructions: [.clear, .add(entries)]),
      issues: [])
    try await refreshPage(store, binding: binding, batch: batch)
    let benchSnapshot = try await store.snapshot(binding)
    let projector = TimelineProjector()
    let benchRows = try await projector.project(benchSnapshot, filters: .empty)

    let textOnlyNative = benchRows.filter {
      TimelineNativeRowEligibility.isNativeEligible(
        row: $0, query: benchQuery, capabilities: .textOnly)
    }.count
    let fullNative = benchRows.filter {
      TimelineNativeRowEligibility.isNativeEligible(
        row: $0, query: benchQuery, capabilities: .full)
    }.count
    #expect(benchRows.count == 280)
    // In SyntheticScrollBenchmark, 14 repost slots omit their outer post entity and project as
    // unavailable (hosted), alongside 14 thread modules and 14 notifications (42 hosted total).
    #expect(textOnlyNative == 140)  // 50.0%
    #expect(fullNative == 238)  // 85.0%

    // 2. Realistic mixed home feed (ordinary text, long, repost, reply, photos, carousel, video,
    //    quotes, link cards, plus threads, poll, article, community disclosure, notification).
    let linkCard = PostCard(
      kind: .summaryLargeImage, url: URL(string: "https://example.invalid/story")!,
      title: "Story", summary: "Details", image: nil)
    let photo = Media(
      id: .remote("h-p1"), kind: .image,
      previewURL: URL(string: "https://pbs.twimg.com/media/SYNTHETIC_h1.jpg")!,
      alt: "Photo", width: 1200, height: 800, durationMilliseconds: nil, variants: [])
    let quote = QuoteRowModel(
      id: PostIdentity(postID: "h-q1"), author: "Bob", text: AttributedString("Quoted"),
      available: true, username: "bob", createdAt: nil, authorAvatar: nil, media: [])
    let pollCard = PostCard(
      kind: .poll, url: URL(string: "https://x.com/i/status/9")!, title: nil, summary: nil,
      image: nil,
      poll: PostPoll(
        id: "h-poll", choices: [PostPoll.Choice(id: "c1", label: "Yes", votes: 3)]))
    let realisticHomeRows: [TimelineEntryRow] = [
      makeRow(entry: "h1", query: homeQuery, post: makePost(id: "hp1")),
      makeRow(entry: "h2", query: homeQuery, post: makePost(id: "hp2")),
      makeRow(entry: "h3", query: homeQuery, post: makePost(id: "hp3", repostedBy: "Bob")),
      makeRow(
        entry: "h4", query: homeQuery,
        post: makePost(id: "hp4", replyHandle: "alice", replyTo: PostIdentity(postID: "hp0"))),
      makeRow(entry: "h5", query: homeQuery, post: makePost(id: "hp5", media: [photo])),
      makeRow(entry: "h6", query: homeQuery, post: makePost(id: "hp6", media: [photo, photo])),
      makeRow(entry: "h7", query: homeQuery, post: makePost(id: "hp7", quote: quote)),
      makeRow(entry: "h8", query: homeQuery, post: makePost(id: "hp8", card: linkCard)),
      makeRow(entry: "h9", query: homeQuery, post: makePost(id: "hp9", card: pollCard)),
      TimelineEntryRow(
        id: EntryIdentity(query: homeQuery, entryID: "h10"), pinned: false,
        children: [
          TimelineChildRow(id: "hc1", content: .post(makePost(id: "hp10a"))),
          TimelineChildRow(id: "hc2", content: .post(makePost(id: "hp10b"))),
        ],
        occurrences: []),
    ]
    let realisticTextOnly = realisticHomeRows.filter {
      TimelineNativeRowEligibility.isNativeEligible(
        row: $0, query: homeQuery, capabilities: .textOnly)
    }.count
    let realisticFull = realisticHomeRows.filter {
      TimelineNativeRowEligibility.isNativeEligible(
        row: $0, query: homeQuery, capabilities: .full)
    }.count
    #expect(realisticTextOnly == 4)  // 40.0%
    #expect(realisticFull == 8)  // 80.0%
  }

  // MARK: - Layout Geometry & Invariants

  @Test func layoutGeometryMonotonicityAcrossTextSizesLineHeightsDensitiesAndRTL() throws {
    let text =
      "A steady reading rhythm across five text sizes, three line heights, and multiple densities.\nSecond line confirms spacing grows strictly with line height."
    let post = makePost(
      text: text, repostedBy: "Bob", replyHandle: "charlie", replyTo: PostIdentity(postID: "p0"))

    // 5 text sizes increase height monotonically
    var previousHeight: CGFloat = 0
    for textSize in ReadingTextSize.allCases {
      let layout = PostRowLayoutCalculator.compute(
        makeLayoutInput(post: post, textSize: textSize))
      #expect(layout.totalHeight > previousHeight)
      previousHeight = layout.totalHeight
    }

    // 3 line heights increase height monotonically on multi-line text
    var prevLineH: CGFloat = 0
    for lineHeight in ReadingLineHeight.allCases {
      let layout = PostRowLayoutCalculator.compute(
        makeLayoutInput(post: post, lineHeight: lineHeight))
      #expect(layout.totalHeight > prevLineH)
      prevLineH = layout.totalHeight
    }

    // 3 densities increase height monotonically
    let compactH = PostRowLayoutCalculator.compute(
      makeLayoutInput(post: post, density: .compact)
    ).totalHeight
    let comfortableH = PostRowLayoutCalculator.compute(
      makeLayoutInput(post: post, density: .comfortable)
    ).totalHeight
    let spaciousH = PostRowLayoutCalculator.compute(
      makeLayoutInput(post: post, density: .spacious)
    ).totalHeight
    #expect(compactH < comfortableH && comfortableH < spaciousH)

    // LTR vs RTL mirroring preserves exact height and mirrors X coordinates around containerWidth
    let containerWidth: CGFloat = 393
    let ltr = PostRowLayoutCalculator.compute(
      makeLayoutInput(post: post, containerWidth: containerWidth, isRTL: false))
    let rtl = PostRowLayoutCalculator.compute(
      makeLayoutInput(post: post, containerWidth: containerWidth, isRTL: true))
    #expect(ltr.totalHeight == rtl.totalHeight)
    let ltrAvatar = try #require(ltr.avatarRect)
    let rtlAvatar = try #require(rtl.avatarRect)
    #expect(abs((ltrAvatar.minX + rtlAvatar.maxX) - containerWidth) < 0.001)
    let ltrBody = try #require(ltr.bodyRect)
    let rtlBody = try #require(rtl.bodyRect)
    #expect(abs((ltrBody.minX + rtlBody.maxX) - containerWidth) < 0.001)
    let ltrMenu = try #require(ltr.headerMenuRect)
    let rtlMenu = try #require(rtl.headerMenuRect)
    #expect(abs((ltrMenu.minX + rtlMenu.maxX) - containerWidth) < 0.001)
  }

  @Test func layoutHandlesHiddenHandleLongCollapseMediaQuoteTranslationAndOverflow() throws {
    // Hidden @username shrinks header height
    let post = makePost()
    let withHandle = PostRowLayoutCalculator.compute(
      makeLayoutInput(post: post, showAuthorHandle: true))
    let withoutHandle = PostRowLayoutCalculator.compute(
      makeLayoutInput(post: post, showAuthorHandle: false))
    let withoutHeader = try #require(withoutHandle.headerRowRect)
    let withHeader = try #require(withHandle.headerRowRect)
    #expect(withoutHeader.height < withHeader.height)

    // Long post collapse vs expand + collapse button
    let longText = (1...16).map { "Long line \($0) exceeding ten lines in timeline row." }
      .joined(separator: "\n")
    let longPost = makePost(text: longText)
    let collapsed = PostRowLayoutCalculator.compute(
      makeLayoutInput(post: longPost, showFullText: false))
    let expanded = PostRowLayoutCalculator.compute(
      makeLayoutInput(post: longPost, showFullText: true))
    #expect(collapsed.bodyLayout?.isTruncated == true)
    #expect(collapsed.collapseButtonRect == nil)
    #expect(expanded.bodyLayout?.isTruncated == false)
    #expect(expanded.collapseButtonRect != nil)
    #expect(expanded.totalHeight > collapsed.totalHeight)

    // Single photo standard vs compact media & tall height cap
    let tallPhoto = Media(
      id: .remote("tall"), kind: .image,
      previewURL: URL(string: "https://pbs.twimg.com/media/SYNTHETIC_tall.jpg")!,
      alt: nil, width: 900, height: 2400, durationMilliseconds: nil, variants: [])
    let mediaPost = makePost(media: [tallPhoto])
    let stdMedia = PostRowLayoutCalculator.compute(
      makeLayoutInput(post: mediaPost, mediaSize: .standard))
    let compactMedia = PostRowLayoutCalculator.compute(
      makeLayoutInput(post: mediaPost, mediaSize: .compact))
    #expect(try #require(stdMedia.mediaRect).height == ReadingStyle.mediaMaximumHeight)
    #expect(try #require(compactMedia.mediaRect).height == PostMediaGeometry.compactMaximumHeight)

    // Multi-photo carousel computes peek-adjusted widths and heights
    let carouselPost = makePost(media: [
      Media(
        id: .remote("c1"), kind: .image, previewURL: nil, alt: nil, width: 1600, height: 1000,
        durationMilliseconds: nil, variants: []),
      Media(
        id: .remote("c2"), kind: .image, previewURL: nil, alt: nil, width: 800, height: 1200,
        durationMilliseconds: nil, variants: []),
    ])
    let carouselLayout = PostRowLayoutCalculator.compute(makeLayoutInput(post: carouselPost))
    #expect(carouselLayout.mediaItemSizes.count == 2)
    #expect(
      carouselLayout.mediaItemSizes[0].width <= carouselLayout.contentWidth
        - PostMediaGeometry.carouselPeek + 0.01)

    // Quote card with side thumbnail vs media-only full-width preview
    let sideQuote = QuoteRowModel(
      id: PostIdentity(postID: "q-side"), author: "Bob",
      text: AttributedString("Quoted post with side thumbnail."),
      available: true, username: "bob", createdAt: nil, authorAvatar: nil, media: [tallPhoto])
    let sideLayout = PostRowLayoutCalculator.compute(
      makeLayoutInput(post: makePost(quote: sideQuote)))
    let qSide = try #require(sideLayout.quoteLayout)
    #expect(qSide.hasSideThumbnail)
    #expect(
      qSide.mediaRect?.size
        == CGSize(width: PostQuoteGeometry.thumbnail, height: PostQuoteGeometry.thumbnail))

    let mediaOnlyQuote = QuoteRowModel(
      id: PostIdentity(postID: "q-media"), author: "Bob", text: nil, available: true,
      username: "bob", createdAt: nil, authorAvatar: nil, media: [tallPhoto])
    let mediaOnlyLayout = PostRowLayoutCalculator.compute(
      makeLayoutInput(post: makePost(quote: mediaOnlyQuote)))
    let qMediaOnly = try #require(mediaOnlyLayout.quoteLayout)
    #expect(!qMediaOnly.hasSideThumbnail)
    #expect(qMediaOnly.mediaRect != nil)

    // Translation row + bilingual block
    let bilingual = ReadingBody(
      text: AttributedString("Translated bilingual text."),
      script: TextScript(AttributedString("Translated bilingual text.")))
    let translatedLayout = PostRowLayoutCalculator.compute(
      makeLayoutInput(post: post, hasTranslationControls: true, bilingualBody: bilingual))
    #expect(translatedLayout.translationHitRect?.height == PostRowMetrics.translationMinHeight)
    #expect(translatedLayout.bilingualBarRect?.width == PostRowMetrics.bilingualBarWidth)
    #expect(translatedLayout.bilingualTextRect != nil)

    // Action bar overflow: .full stacks vertically, .compact overflows horizontally
    let wideActions: [PostRowLayout.ActionMeasurement] = [
      .init(action: .reply, size: CGSize(width: 90, height: 44), usesBoundedControl: false),
      .init(action: .repost, size: CGSize(width: 90, height: 45), usesBoundedControl: true),
      .init(action: .like, size: CGSize(width: 90, height: 45), usesBoundedControl: true),
      .init(action: .bookmark, size: CGSize(width: 90, height: 45), usesBoundedControl: true),
    ]
    let fullOverflow = PostRowLayoutCalculator.compute(
      makeLayoutInput(post: post, containerWidth: 260, countDisplay: .full, actions: wideActions))
    let compactOverflow = PostRowLayoutCalculator.compute(
      makeLayoutInput(
        post: post, containerWidth: 260, countDisplay: .compact, actions: wideActions))
    #expect(!fullOverflow.actionBarOverflowsHorizontally)
    #expect(compactOverflow.actionBarOverflowsHorizontally)
    let fullBarFrame = try #require(fullOverflow.actionBarFrame)
    let compactBarFrame = try #require(compactOverflow.actionBarFrame)
    #expect(fullBarFrame.height > compactBarFrame.height)
  }

  @Test func sharedActionResolverHonorsOrderVisibilityAndReadOnlyMode() throws {
    let post = makePost()
    let arrangement = try #require(
      TimelineActionArrangement(
        order: [.bookmark, .like, .views, .share, .repost, .reply],
        hidden: [.repost]))
    let resolved = PostActionBar.resolveActions(
      for: post,
      arrangement: arrangement,
      showsReply: true,
      canCompose: true,
      canInteract: true,
      countForAction: { post.counts[$0.count] })
    #expect(resolved.map(\.id) == [.bookmark, .like, .views, .share, .reply])

    // Read-only mode drops bookmark (no count) and turns like/reply into countOnly/replyCount
    let readOnly = PostActionBar.resolveActions(
      for: post,
      arrangement: arrangement,
      showsReply: true,
      canCompose: false,
      canInteract: false,
      countForAction: { post.counts[$0.count] })
    #expect(readOnly.map(\.id) == [.like, .views, .share, .reply])
  }
}
