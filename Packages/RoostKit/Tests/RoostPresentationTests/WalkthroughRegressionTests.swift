import CoreGraphics
import Foundation
import RoostDomain
import RoostIdentity
import RoostText
import Testing

@testable import RoostUI

/// Behaviour a reader met while walking through the app: what a page keeps, joins or says.
struct WalkthroughRegressionTests {
  private let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-me"), sessionGeneration: 1)
  private var query: QueryIdentity { QueryIdentity(account: owner.id, timeline: .home) }

  private func row(_ entry: String, posts: [String], pinned: Bool = false) -> TimelineEntryRow {
    TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: entry), pinned: pinned,
      children: posts.map { id in
        TimelineChildRow(
          id: entry + "-" + id,
          content: .post(
            PostRowModel(
              id: PostIdentity(postID: id), owner: owner, revision: 1, author: nil,
              text: AttributedString(id), createdAt: nil, counts: [:], media: [], quote: nil,
              repostedBy: nil, article: nil, available: true)))
      }, occurrences: [])
  }

  @Test func aPostBesideTheConversationThatHoldsItIsShownOnce() {
    let options = ReadingProjectionOptions(deduplicate: false)
    // After an own reply: the conversation arrives above the post's plain row, or below it.
    for rows in [
      [row("talk", posts: ["a", "reply"]), row("plain", posts: ["a"]), row("b", posts: ["b"])],
      [row("plain", posts: ["a"]), row("talk", posts: ["a", "reply"]), row("b", posts: ["b"])],
    ] {
      let projection = ReadingProjection(rows, options: options)
      #expect(projection.rows.map(\.id.entryID) == ["talk", "b"])
      // A saved position on the plain row leads to the conversation.
      #expect(projection.aliases == ["plain": "talk"])
    }
    // Apart from each other, or pinned to a profile, both stay.
    let apart = [
      row("plain", posts: ["a"]), row("b", posts: ["b"]), row("talk", posts: ["a", "reply"]),
    ]
    #expect(ReadingProjection(apart, options: options).rows.count == 3)
    let pinned = [row("plain", posts: ["a"], pinned: true), row("talk", posts: ["a", "reply"])]
    #expect(ReadingProjection(pinned, options: options).rows.count == 2)
  }

  @Test func aSavedPlaceSurvivesTwoMerges() {
    let rows = [
      row("first", posts: ["a"]), row("talk", posts: ["a", "reply"]), row("b", posts: ["b"]),
      row("again", posts: ["a"]),
    ]
    let projection = ReadingProjection(rows, options: ReadingProjectionOptions(deduplicate: true))
    #expect(projection.rows.map(\.id.entryID) == ["talk", "b"])
    #expect(projection.aliases == ["first": "talk", "again": "talk"])
  }

  @Test func aTrendsQuotedNameGoesToTheExactPhrase() throws {
    let trend = SearchRefinement(typed: "\"Kyle Williams\"")
    #expect(trend.term.isEmpty && trend.exactPhrase == "Kyle Williams")
    #expect(try trend.query() == "\"Kyle Williams\"")
    let mixed = SearchRefinement(typed: "injury \"Kyle Williams\" today")
    #expect(mixed.term == "injury today" && mixed.exactPhrase == "Kyle Williams")
    // Anything but one whole phrase stays as typed.
    for text in ["plain words", "a\"b c\"d", "one \" quote", "\"a\" \"b\"", "\"\""] {
      let kept = SearchRefinement(typed: text)
      #expect(kept.term == text && kept.exactPhrase.isEmpty)
    }
  }

  @Test func aRefusedSearchNamesItsField() {
    var draft = SearchRefinement(term: "fine")
    draft.excludedWords = "bad\"quote"
    #expect(draft.field(of: .invalidLiteral) == .excludedWords)
    draft.excludedWords = ""
    draft.recipient = "not a name!"
    #expect(draft.field(of: .invalidAuthor) == .recipient)
    draft.recipient = ""
    draft.minimumLikes = "many"
    #expect(draft.field(of: .invalidNumber) == .minimumLikes)
    #expect(draft.field(of: .empty) == nil)
  }

  @Test func aClosedDrawerLeavesALandscapeScreen() {
    func shift(_ offset: CGFloat, inset: CGFloat) -> CGFloat {
      ReadingDrawerLayout.drawerShift(offset: offset, width: 320, leadingInset: inset)
    }
    #expect(shift(0, inset: 62) == -382)
    #expect(shift(320, inset: 62) == 0)
    #expect(shift(100, inset: 0) == -220)
  }

  @Test func aReplacementRowClearsThePinnedControls() {
    let id = TimelineListItemID.publishedReplyNotice(PostIdentity(postID: "r"))
    let plain = TimelineVisualAnchor(itemID: id, intraRowOffset: 0)
    typealias Policy = TimelineStickySectionPolicy
    #expect(Policy.placement(of: plain, stickyHeight: 60, isFirstRow: true) == .top)
    #expect(
      Policy.placement(of: plain, stickyHeight: 60, isFirstRow: false)
        == .anchor(TimelineVisualAnchor(itemID: id, intraRowOffset: -60)))
    #expect(Policy.placement(of: plain, stickyHeight: 0, isFirstRow: true) == .anchor(plain))
  }

  @Test func aHistoryPreviewHasNoBlankLines() {
    #expect(HistorySummaryText.preview("One\n\n \nTwo\n\n") == "One\nTwo")
    #expect(HistorySummaryText.preview("Only") == "Only")
  }

  @Test func aSearchPromptIsNotShownAsLostContent() async throws {
    let search = QueryIdentity(account: owner.id, timeline: .search, filter: "SwiftUI")
    let store = TimelineStore()
    let page = try await store.bind(slotID: UUID(), query: search, account: owner)
    let ticket = try await store.begin(.refresh, binding: page)
    let entries = ["TimelinePrompt", "TimelineFrame", "TimelineSomethingNew"].enumerated().map {
      TimelineEntry(
        id: EntryIdentity(query: search, entryID: "\($0)"),
        sortIndex: "\(9 - $0)",
        content: .item(.unknown(rawType: $1, link: nil)))
    }
    try await store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: search, direction: .refresh, instructions: [.add(entries)], cursors: [:]),
        issues: []), ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
    let rows = try await TimelineProjector().project(store.snapshot(page))
    // An unnamed new kind still says that something is missing.
    #expect(rows.map(\.id.entryID) == ["2"])
  }

  @Test func aTranslationLinksTheOriginalsHashtagsBesideHanText() {
    let source = "Meet #Robot and #AI today"
    let original = TextDocument(
      rawText: source, textRevision: "r", indexUnit: .utf16, entities: [])
    for provider in [RoostDomain.Translation.xProvider, "cloud"] {
      let shown = RoostDomain.Translation(
        sourceRevision: "r", text: "这款产品#Robot借助传感器，#AI 与 #AIR 不同", detectedSource: "en",
        provider: provider
      ).rendered(original: original)
      let linked = shown.runs.filter { $0.link != nil }.map { String(shown[$0.range].characters) }
      #expect(linked.contains("#Robot"), "\(provider): \(linked)")
      #expect(linked.contains("#AI"), "\(provider): \(linked)")
      #expect(!linked.contains("#Robot借助传感器"))
    }
  }

  @Test func aTranslationKeptAsTextNamesLinksAsTheOriginalDoes() {
    let translation = RoostDomain.Translation(
      sourceRevision: "r", text: "试试 https://t.co/AAA111 吧\nhttps://t.co/BBB222",
      detectedSource: "en",
      provider: RoostDomain.Translation.stratoProvider)
    #expect(translation.preview(shownOriginal: "Try papero.dev/a now") == "试试 papero.dev/a 吧")
    #expect(translation.preview(shownOriginal: "Try it e.g. now") == "试试  吧")
    // Without such an address the translation is kept exactly.
    let plain = RoostDomain.Translation(
      sourceRevision: "r", text: "没有链接 ", detectedSource: "en",
      provider: RoostDomain.Translation.stratoProvider)
    #expect(plain.preview(shownOriginal: "No link") == "没有链接 ")
    let link = TextEntity(
      range: TextOffsets(4, 23), kind: .url, textRevision: "r", rawURL: "https://t.co/AAA111",
      expandedURL: "https://papero.dev/a", display: "papero.dev/a")
    let original = TextDocument(
      rawText: "Try https://t.co/AAA111", textRevision: "r", indexUnit: .utf16, entities: [link])
    let exported = PostImageTranslation(
      RoostDomain.Translation(
        sourceRevision: "r", text: "试试 https://t.co/AAA111", detectedSource: "en",
        provider: RoostDomain.Translation.stratoProvider), original: original)
    #expect(exported.text == "试试 papero.dev/a")
  }

  @Test func theBookmarkButtonNeverCarriesACount() {
    #expect(!PostActionBar.showsCount(.bookmark))
    #expect(PostActionBar.showsCount(.like) && PostActionBar.showsCount(.repost))
  }

  @Test func chineseTimesAndUnitsKeepASpaceAfterTheNumber() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let zh = ReadingDateFormat.narrowRelative(
      now.addingTimeInterval(-300), locale: Locale(identifier: "zh-Hans"))
    #expect(zh.format(now) == "5\u{A0}分钟前")
    let en = ReadingDateFormat.narrowRelative(
      now.addingTimeInterval(-300), locale: Locale(identifier: "en"))
    #expect(!en.format(now).contains("\u{A0}分"))
    #expect(HanNumberSpacing.spaced("1天") == "1\u{A0}天")
    #expect(HanNumberSpacing.spaced("昨天") == "昨天")
  }

  @Test func aTallPollPictureKeepsItsShapeWithoutBars() {
    let square = PollChoiceCard.imageSize(width: 320, aspect: 1)
    #expect(square == CGSize(width: 320, height: 260))
    let tall = PollChoiceCard.imageSize(width: 320, aspect: 0.5)
    #expect(tall == CGSize(width: 130, height: 260))
    let wide = PollChoiceCard.imageSize(width: 320, aspect: 2)
    #expect(wide == CGSize(width: 320, height: 160))
  }

  @Test func theHeaderMenuStartsWhereTheHeaderLineEnds() {
    // The menu's target, from the column's trailing edge outwards.
    let start = PostRowMetrics.headerMenuHitSize - PostRowMetrics.headerMenuOverhang
    #expect(start <= PostRowMetrics.headerMenuTrailingReservation(showsHeaderMenu: true))
    #expect(PostRowMetrics.headerMenuOverhang <= ReadingStyle.pageInset)
  }

  @Test func anotherReplyOrderKeepsThePlaceInTheFocusedPost() {
    let old = QueryIdentity(account: owner.id, timeline: .post, owner: "p", sort: "relevance")
    let new = QueryIdentity(account: owner.id, timeline: .post, owner: "p", sort: "likes")
    let block = TimelineListItemID.articleBlock(
      row: .focal(old, owner), articleID: "a", blockID: "3")
    #expect(
      block.underReplyOrder(from: old, to: new, account: owner)
        == .articleBlock(row: .focal(new, owner), articleID: "a", blockID: "3"))
    #expect(
      TimelineListItemID.detailEmptyReplies.underReplyOrder(from: old, to: new, account: owner)
        == nil)
  }

  @Test func aProfileAndLikesOpenAtTheirTop() {
    func opens(_ timeline: TimelineKind) -> Bool {
      TimelineInitialRestorePolicy.opensAtTop(
        QueryIdentity(account: owner.id, timeline: timeline))
    }
    #expect(opens(.user) && opens(.userName) && opens(.likes))
    #expect(!opens(.home) && !opens(.bookmarks) && !opens(.list) && !opens(.post))
  }

  /// A post of only a link or a picture still names itself in the browsing history.
  @Test func aPostWithoutWordsNamesItsLinkOrMedia() throws {
    let url = try #require(URL(string: "https://example.com/story"))
    let titled = PostCard(kind: .summary, url: url, title: "SYNTHETIC story", domain: "example.com")
    let plain = PostCard(kind: .summary, url: url, title: " ", domain: "example.com")
    #expect(TimelineExposureSnapshot.linkTitle(article: nil, card: titled) == "SYNTHETIC story")
    #expect(TimelineExposureSnapshot.linkTitle(article: nil, card: plain) == "example.com")
    #expect(TimelineExposureSnapshot.linkTitle(article: nil, card: nil) == nil)
    let article = ArticlePreview(id: "1", title: "SYNTHETIC article", preview: nil)
    #expect(
      TimelineExposureSnapshot.linkTitle(article: article, card: titled) == "SYNTHETIC article")

    func content(_ kinds: Set<ReadingHistoryKind>) -> ReadingHistoryContent {
      ReadingHistoryContent(text: "", authorName: nil, authorHandle: nil, kinds: kinds)
    }
    #expect(content([.photo]).wordlessTitle.key == "Photo")
    #expect(content([.photo, .video]).wordlessTitle.key == "Video")
    #expect(content([.text]).wordlessTitle.key == "Post without text")
    // A summary saved before titles were kept still opens.
    let old = Data(#"{"text":"","kinds":["photo"]}"#.utf8)
    #expect(try JSONDecoder().decode(ReadingHistoryContent.self, from: old).linkTitle == nil)
  }

  @Test func turningAPhotoTurnsItsSelection() {
    let selected = CGRect(x: 0.25, y: 0, width: 0.5, height: 0.125)
    let once = PhotoCropGeometry.turned(selected)
    #expect(once == CGRect(x: 0.875, y: 0.25, width: 0.125, height: 0.5))
    #expect(
      PhotoCropGeometry.turned(PhotoCropGeometry.turned(PhotoCropGeometry.turned(once)))
        == selected)
  }

  @MainActor @Test func aTrendWithoutFeedbackHasNoStatusLine() {
    let model = TrendFeedbackModel(source: nil, owner: owner)
    #expect(!model.showsStatus(ExploreTrend.Identity(name: "SYNTHETIC trend", target: nil)))
  }
}
