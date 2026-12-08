import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostProtocol
import Testing

@testable import RoostUI

struct SensitiveMediaSurfaceTests {
  let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-owner"), sessionGeneration: 1)
  let allow = SensitiveMediaSettings(
    displaySensitiveMedia: true, canAllow: true, adult: .warn, other: .warn, violent: .warn)
  func row(_ kind: MediaKind, sensitive: Bool, quote: QuoteRowModel? = nil, available: Bool = true)
    -> PostRowModel
  {
    var row = PostRowModel(
      id: .init(postID: "SYNTHETIC-post"), owner: owner, revision: 1,
      author: UserRowModel(
        id: .init(userID: "SYNTHETIC-author"), name: "SYNTHETIC", username: "synthetic",
        avatar: nil, bio: nil, followers: nil, following: nil, available: true),
      text: AttributedString("SYNTHETIC text"), createdAt: nil, counts: [:],
      media: [
        Media(
          id: .remote("SYNTHETIC-media"), kind: kind,
          previewURL: URL(string: "https://example.invalid/a.jpg"),
          alt: nil, width: 20, height: 20, durationMilliseconds: nil, variants: [],
          allowDownload: true)
      ], quote: quote, repostedBy: nil, article: nil, available: available)
    row.possiblySensitive = sensitive
    return row
  }
  @Test(arguments: [MediaKind.image, .video], [false, true])
  func rowGridPhotoAndVideoDeepLinksAndImageExportShareTheSameGate(
    _ kind: MediaKind, _ allowed: Bool
  ) {
    let p = row(kind, sensitive: true)
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: "SYNTHETIC-post")
    let entry = TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: "SYNTHETIC-entry"), pinned: false,
      children: [TimelineChildRow(id: "SYNTHETIC-child", content: .post(p))], occurrences: [])
    let settings = allowed ? allow : nil
    #expect(p.mediaAccess(settings: settings, revealed: false).isAllowed == allowed)
    #expect(ProfileMediaGridSection.canTileContents(entry, settings: settings) == allowed)
    #expect(
      (TimelinePageView.mediaDeepLinkSelection(
        focalPostID: p.id, index: 0, rows: [entry], settings: settings) != nil) == allowed)
    #expect(PostImageSnapshot(p, settings: settings).post.media.isEmpty == !allowed)
    #expect(p.mediaAccess(settings: settings, revealed: true).isAllowed)
    #expect(p.mediaAccess(settings: settings, revealed: true).canExport == allowed)
  }
  @Test func accountSettingNeverUnmasksWrapperOrQuotedMediaAndMissingOwnerDoesNotAllow() {
    var p = row(.image, sensitive: true)
    p.mediaWarning = PostMediaWarning(title: "SYNTHETIC warning", text: nil)
    #expect(!p.mediaAccess(settings: allow, revealed: false).isAllowed)
    #expect(!p.mediaAccess(settings: allow, revealed: true).canExport)
    p.mediaWarning = nil
    var quote = QuoteRowModel(
      id: .init(postID: "SYNTHETIC-quoted"), author: "SYNTHETIC",
      text: AttributedString("SYNTHETIC quote"), available: true,
      exportContent: PostImageContent(
        id: .init(postID: "SYNTHETIC-quoted"), author: p.author, text: p.text, createdAt: nil,
        media: p.media, card: nil, article: nil, available: true, deeperQuote: false))
    quote.possiblySensitive = true
    p = row(.image, sensitive: true, quote: quote)
    #expect(PostImageSnapshot(p).post.media.isEmpty)
    #expect(PostImageSnapshot(p).quote?.media.isEmpty == true)
    #expect(PostImageSnapshot(p, settings: allow).quote?.media.count == 1)
    quote.mediaWarning = PostMediaWarning(title: "SYNTHETIC", text: nil)
    p = row(.image, sensitive: true, quote: quote)
    #expect(PostImageSnapshot(p, settings: allow).quote?.media.isEmpty == true)
    p = row(.image, sensitive: true, available: false)
    #expect(!p.mediaAccess(settings: allow, revealed: true).isAllowed)
  }
}
