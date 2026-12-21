import Foundation
import RoostDomain
import RoostIdentity
import RoostText
import Testing

@testable import RoostUI

/// Filtering the posts a bookmarks or liked-posts list has loaded, by words and by one kind of
/// attachment, and reading older pages in rounds while nothing new matches.
@MainActor
struct LoadedPostFilterTests {
  private static let owner = AccountRef(
    id: AccountID(userID: "SYNTHETIC-owner"), sessionGeneration: 1)
  private static let bookmarks = QueryIdentity(account: owner.id, timeline: .bookmarks)

  private static func media(_ kind: MediaKind, _ index: Int = 0) -> Media {
    Media(
      id: .remote("SYNTHETIC-media-\(index)"), kind: kind, previewURL: nil, alt: nil, width: nil,
      height: nil, durationMilliseconds: nil, variants: [])
  }

  private static func url(_ start: Int, _ end: Int, associated: Bool = false) -> TextEntity {
    TextEntity(
      range: TextOffsets(start, end), kind: .url, textRevision: "r",
      rawURL: "https://t.co/synthetic", expandedURL: "https://example.com/a",
      display: "example.com",
      associatedAttachment: associated)
  }

  private static func post(
    _ id: String, text: String = "synthetic text", author: String = "Synthetic Author",
    username: String = "synthetic_author", media: [Media] = [], quoteMedia: [Media] = [],
    card: PostCard? = nil, entities: [TextEntity] = [],
    viewer: [PostViewerField: Bool] = [.bookmarked: true, .liked: true]
  ) -> PostRowModel {
    let quote =
      quoteMedia.isEmpty
      ? nil
      : QuoteRowModel(
        id: PostIdentity(postID: id + "-quoted"), author: "Quoted", text: AttributedString("q"),
        available: true, media: quoteMedia)
    return PostRowModel(
      id: PostIdentity(postID: id), owner: owner, revision: 1,
      author: UserRowModel(
        id: UserIdentity(userID: "SYNTHETIC-" + username), name: author, username: username,
        avatar: nil, bio: nil, followers: nil, following: nil, available: true),
      text: AttributedString(text), createdAt: nil, counts: [:], media: media, quote: quote,
      repostedBy: nil, article: nil, available: true, viewer: viewer,
      textDocument: TextDocument(
        rawText: text, textRevision: "r", indexUnit: .utf16, entities: entities),
      card: card)
  }

  private static func row(_ post: PostRowModel) -> TimelineEntryRow {
    let entry = EntryIdentity(query: bookmarks, entryID: post.id!.postID)
    return TimelineEntryRow(
      id: entry, pinned: false,
      children: [TimelineChildRow(id: post.id!.postID, content: .post(post))],
      occurrences: [])
  }

  private static func ids(
    _ rows: [TimelineEntryRow], text: String = "", media: LoadedPostMedia,
    timeline: TimelineKind = .bookmarks
  ) throws -> [String] {
    let criteria = LoadedPostSearch.Criteria(text: text, media: media, timeline: timeline)
    return try LoadedPostSearch.filter(rows, criteria: criteria).map(\.id.entryID)
  }

  // MARK: - What matches

  @Test func eachKindLooksOnlyAtThePostItself() throws {
    let photo = Self.post("photo", media: [Self.media(.image)])
    let video = Self.post("video", media: [Self.media(.video)])
    let gif = Self.post("gif", media: [Self.media(.animatedGIF)])
    let quotedVideo = Self.post("quoted-video", quoteMedia: [Self.media(.video)])
    let cardOnly = Self.post(
      "card", card: PostCard(kind: .summaryLargeImage, url: URL(string: "https://t.co/c")!))
    let pollCard = Self.post(
      "poll", card: PostCard(kind: .poll, url: URL(string: "card://synthetic")!))
    let textLink = Self.post("text-link", entities: [Self.url(0, 9)])
    // A link that stands for the quoted post or Article is not a web link.
    let quoteLink = Self.post("quote-link", entities: [Self.url(0, 9, associated: true)])
    let addressInText = Self.post("address", text: "see http://example.com")
    let mixed = Self.post(
      "mixed", media: [Self.media(.image), Self.media(.video, 1)], entities: [Self.url(0, 4)])
    let rows = [
      photo, video, gif, quotedVideo, cardOnly, pollCard, textLink, quoteLink, addressInText,
      mixed,
    ].map(Self.row)

    #expect(try Self.ids(rows, media: .all) == rows.map(\.id.entryID))
    #expect(try Self.ids(rows, media: .photos) == ["photo", "mixed"])
    #expect(try Self.ids(rows, media: .videos) == ["video", "gif", "mixed"])
    #expect(try Self.ids(rows, media: .links) == ["card", "text-link", "mixed"])
  }

  @Test func wordsMayMatchDifferentFieldsAndCombineWithTheKind() throws {
    let rows = [
      Self.post(
        "river-video", text: "周末在杭州骑行", author: "山川", username: "trail_notes",
        media: [Self.media(.video)]),
      Self.post(
        "river-photo", text: "周末在杭州骑行", author: "山川", username: "trail_notes",
        media: [Self.media(.image)]),
      Self.post(
        "other", text: "杭州", author: "Other", username: "other_one",
        media: [Self.media(.video)]),
    ].map(Self.row)
    // One word names the author, the other is in the text.
    #expect(try Self.ids(rows, text: "杭州 trail", media: .all) == ["river-video", "river-photo"])
    #expect(try Self.ids(rows, text: "杭州 TRAIL", media: .videos) == ["river-video"])
    #expect(try Self.ids(rows, text: "杭州 湖边", media: .videos).isEmpty)
    #expect(try Self.ids(rows, text: "山川", media: .photos) == ["river-photo"])
  }

  @Test func aRemovedBookmarkLeavesOnlyTheBookmarksMatches() throws {
    let kept = Self.post("kept", media: [Self.media(.image)])
    // X confirmed the removal: the bookmark is gone, the like stays.
    let removed = Self.post(
      "removed", media: [Self.media(.image, 1)], viewer: [.bookmarked: false, .liked: true])
    let rows = [kept, removed].map(Self.row)
    #expect(try Self.ids(rows, media: .photos, timeline: .bookmarks) == ["kept"])
    #expect(try Self.ids(rows, media: .photos, timeline: .likes) == ["kept", "removed"])
    // A failed removal never changed the post, so the match is back as it was.
    let rolledBack = [kept, Self.post("removed", media: [Self.media(.image, 1)])].map(Self.row)
    #expect(try Self.ids(rolledBack, media: .photos) == ["kept", "removed"])
    // Without a filter the list is left as it is.
    #expect(LoadedPostSearch.filter(rows, text: "").count == 2)
  }

  @Test func anAppendedPageIsTheOnlyPartFilteredAgain() throws {
    let criteria = LoadedPostSearch.Criteria(text: "", media: .photos, timeline: .bookmarks)
    let first = [Self.row(Self.post("a", media: [Self.media(.image)])), Self.row(Self.post("b"))]
    let firstResult = try LoadedPostSearch.filter(first, criteria: criteria, previous: nil)
    #expect(firstResult.map(\.id.entryID) == ["a"])
    let appended = first + [Self.row(Self.post("c", media: [Self.media(.image, 2)]))]
    // A marker result shows the earlier rows were not checked again.
    let marker = [Self.row(Self.post("marker"))]
    let reused = try LoadedPostSearch.filter(
      appended, criteria: criteria, previous: (first, marker, criteria))
    #expect(reused.map(\.id.entryID) == ["marker", "c"])
    // A changed earlier row, other criteria or a reordered list check every row.
    let changed =
      [Self.row(Self.post("a", media: [Self.media(.image)], viewer: [.bookmarked: false]))]
      + appended.dropFirst()
    #expect(
      try LoadedPostSearch.filter(changed, criteria: criteria, previous: (first, marker, criteria))
        .map(\.id.entryID) == ["c"])
    let videos = LoadedPostSearch.Criteria(text: "", media: .videos, timeline: .bookmarks)
    #expect(
      try LoadedPostSearch.filter(appended, criteria: videos, previous: (first, marker, criteria))
        .isEmpty)
    let reordered = appended.reversed().map { $0 }
    #expect(
      try LoadedPostSearch.filter(
        reordered, criteria: criteria, previous: (first, marker, criteria)
      ).map(\.id.entryID) == ["c", "a"])
  }

  // MARK: - Reading older pages

  @MainActor final class Source: LoadedPostFilterSource {
    struct Page {
      var newMatches = 0
      var next: String?
      var result = LoadedPostFilterScan.PageResult.loaded
    }
    var filterIsActive = true
    var filterMatchCount = 0
    var olderPageCursor: String? = "cursor-1"
    var pages: [Page]
    var reads = 0
    var holds = false
    private var held: CheckedContinuation<Void, Never>?

    init(_ pages: [Page]) { self.pages = pages }

    func loadOlderPage() async -> LoadedPostFilterScan.PageResult {
      reads += 1
      let page = pages.removeFirst()
      if holds { await withCheckedContinuation { held = $0 } }
      if page.result == .loaded {
        filterMatchCount += page.newMatches
        olderPageCursor = page.next
      }
      return page.result
    }

    func release() {
      held?.resume()
      held = nil
    }
    var isHolding: Bool { held != nil }
  }

  private static func finish(_ scan: LoadedPostFilterScan) async {
    await scan.round?.value
  }

  @Test func threePagesWithoutAMatchPauseAndContinuingReachesTheFourth() async {
    let source = Source([
      .init(next: "cursor-2"), .init(next: "cursor-3"), .init(next: "cursor-4"),
      .init(newMatches: 2, next: "cursor-5"),
    ])
    let scan = LoadedPostFilterScan()
    scan.startIfNothingMatches(source, after: .zero)
    await Self.finish(scan)
    #expect(source.reads == 3)
    #expect(scan.phase == .paused)
    scan.resume(source)
    await Self.finish(scan)
    #expect(source.reads == 4)
    #expect(source.filterMatchCount == 2)
    // The round ends with the new matches; older pages remain.
    #expect(scan.phase == .idle)
  }

  @Test func aCursorHandedBackUnchangedEndsTheList() async {
    let source = Source([
      .init(next: "cursor-2"), .init(next: "cursor-2"), .init(next: "cursor-3"),
    ])
    let scan = LoadedPostFilterScan()
    scan.startIfNothingMatches(source, after: .zero)
    await Self.finish(scan)
    #expect(source.reads == 2)
    #expect(scan.phase == .finished)
    let missing = Source([.init(next: nil)])
    scan.startIfNothingMatches(missing, after: .zero)
    await Self.finish(scan)
    #expect(missing.reads == 1)
    #expect(scan.phase == .finished)
  }

  @Test func theEndAndAPauseAreDifferentAndAFailureKeepsMatches() async {
    let ended = Source([])
    ended.olderPageCursor = nil
    let scan = LoadedPostFilterScan()
    scan.startIfNothingMatches(ended, after: .zero)
    await Self.finish(scan)
    #expect(ended.reads == 0)
    #expect(scan.phase == .finished)
    #expect(
      LoadedPostFilterStatusPayload(
        phase: .finished, hasOlderPage: false, empty: true,
        disabled: false
      ).display == .finished)
    #expect(
      LoadedPostFilterStatusPayload(
        phase: .paused, hasOlderPage: true, empty: true,
        disabled: false
      ).display == .canContinue)
    // A list shorter than one page has nothing older: it has been read, not paused.
    #expect(
      LoadedPostFilterStatusPayload(
        phase: .idle, hasOlderPage: false, empty: true,
        disabled: false
      ).display == .finished)

    let failing = Source([.init(result: .failed(.transport)), .init(newMatches: 1, next: "c")])
    failing.filterMatchCount = 3
    scan.resume(failing)
    await Self.finish(scan)
    #expect(scan.phase == .failed(.transport))
    #expect(failing.filterMatchCount == 3)
    #expect(failing.olderPageCursor == "cursor-1")
    scan.resume(failing)
    await Self.finish(scan)
    #expect(failing.filterMatchCount == 4)
    #expect(scan.phase == .idle)
  }

  @Test func aChangedFilterOrAccountDropsTheLateRound() async {
    let source = Source([.init(newMatches: 1, next: "cursor-2"), .init(next: "cursor-3")])
    source.holds = true
    let scan = LoadedPostFilterScan()
    scan.startIfNothingMatches(source, after: .zero)
    let round = scan.round
    while !source.isHolding { await Task.yield() }
    #expect(scan.phase == .scanning)
    // The filter or account changes while the page is still being read.
    scan.reset()
    source.release()
    await round?.value
    #expect(scan.phase == .idle)
    #expect(source.reads == 1)
  }

  @Test func noFilterOrExistingMatchesReadNothing() async {
    let inactive = Source([.init(next: "cursor-2")])
    inactive.filterIsActive = false
    let scan = LoadedPostFilterScan()
    scan.startIfNothingMatches(inactive, after: .zero)
    await Self.finish(scan)
    scan.resume(inactive)
    await Self.finish(scan)
    #expect(inactive.reads == 0)
    #expect(scan.phase == .idle)

    let matching = Source([.init(next: "cursor-2")])
    matching.filterMatchCount = 1
    scan.startIfNothingMatches(matching, after: .zero)
    await Self.finish(scan)
    #expect(matching.reads == 0)
    // Typing again before the filter settles replaces the waiting round.
    let typing = Source([.init(newMatches: 1, next: "cursor-2")])
    scan.startIfNothingMatches(typing, after: .seconds(30))
    let waiting = scan.round
    scan.startIfNothingMatches(typing, after: .zero)
    await waiting?.value
    await Self.finish(scan)
    #expect(typing.reads == 1)
  }
}
