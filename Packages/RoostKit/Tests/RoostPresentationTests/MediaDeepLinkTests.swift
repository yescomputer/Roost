import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostProtocol
import Testing

@testable import RoostUI

struct MediaDeepLinkTests {
  private let owner = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)
  private func media(_ id: String) -> Media {
    Media(
      id: .remote(id), kind: .image,
      previewURL: URL(string: "https://example.invalid/\(id).jpg"), alt: nil,
      width: 40, height: 60, durationMilliseconds: nil, variants: [])
  }
  private func post(
    _ id: String, mediaID: String? = nil, warning: PostMediaWarning? = nil
  ) -> PostRowModel {
    var post = PostRowModel(
      id: PostIdentity(postID: id), owner: owner, revision: 1, author: nil, text: nil,
      createdAt: nil, counts: [:], media: mediaID.map { [media($0)] } ?? [], quote: nil,
      repostedBy: nil, article: nil, available: true)
    post.mediaWarning = warning
    return post
  }
  private func row(
    _ post: PostRowModel, query: QueryIdentity, focalChildID: String? = nil
  ) -> TimelineEntryRow {
    let id = post.id?.postID ?? "missing"
    var row = TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: id), pinned: false,
      children: [TimelineChildRow(id: id, content: .post(post))], occurrences: [])
    row.focalChildID = focalChildID
    return row
  }

  @Test func warnedFocalNeverFallsBackToAnOrdinaryReply() {
    let query = QueryIdentity(
      account: owner.id, timeline: .post, owner: "focal")
    let warning = PostMediaWarning(title: "Content warning", text: "Synthetic")
    let focal = post("focal", mediaID: "focal-media", warning: warning)
    let reply = post("reply", mediaID: "reply-media")
    let warnedFirst = [
      row(focal, query: query, focalChildID: "focal"), row(reply, query: query),
    ]
    let replyFirst = [
      row(reply, query: query), row(focal, query: query, focalChildID: "focal"),
    ]
    for rows in [warnedFirst, replyFirst] {
      #expect(
        TimelinePageView.mediaDeepLinkSelection(
          focalPostID: PostIdentity(postID: "focal"), index: 0, rows: rows) == nil)
    }
    #expect(
      TimelinePageView.mediaDeepLinkSelection(
        focalPostID: PostIdentity(postID: "focal"), index: 0,
        rows: [row(focal, query: query)]) == nil)
  }

  @Test func ordinaryFocalSelectsOnlyItsOwnMediaInEitherOrder() {
    let query = QueryIdentity(
      account: owner.id, timeline: .post, owner: "focal")
    let focal = post("focal", mediaID: "focal-media")
    let reply = post("reply", mediaID: "reply-media")
    let rows = [
      row(reply, query: query), row(focal, query: query, focalChildID: "focal"),
    ]
    let reversed = [
      row(focal, query: query, focalChildID: "focal"), row(reply, query: query),
    ]
    for value in [rows, reversed] {
      let selection = TimelinePageView.mediaDeepLinkSelection(
        focalPostID: PostIdentity(postID: "focal"), index: 0, rows: value)
      #expect(selection?.post == PostIdentity(postID: "focal"))
      #expect(selection?.media.id == .remote("focal-media"))
      #expect(selection?.collection.map(\.id) == [.remote("focal-media")])
      #expect(
        selection?.playbackPlacement
          == MediaPlaybackPlacement(
            entry: EntryIdentity(query: query, entryID: "focal"), child: "focal",
            post: PostIdentity(postID: "focal")))
    }
  }

  @Test func missingFocalOrIndexDoesNotFallBackToAnotherPost() {
    let query = QueryIdentity(
      account: owner.id, timeline: .post, owner: "focal")
    let reply = post("reply", mediaID: "reply-media")
    #expect(
      TimelinePageView.mediaDeepLinkSelection(
        focalPostID: PostIdentity(postID: "focal"), index: 0,
        rows: [row(reply, query: query)]) == nil)
    let noMedia = post("focal")
    #expect(
      TimelinePageView.mediaDeepLinkSelection(
        focalPostID: PostIdentity(postID: "focal"), index: 0,
        rows: [row(noMedia, query: query), row(reply, query: query)]) == nil)
    let focal = post("focal", mediaID: "focal-media")
    #expect(
      TimelinePageView.mediaDeepLinkSelection(
        focalPostID: PostIdentity(postID: "focal"), index: 2,
        rows: [row(focal, query: query)]) == nil)
    #expect(
      TimelinePageView.mediaDeepLinkSelection(
        focalPostID: nil, index: 0, rows: [row(focal, query: query)]) == nil)
  }

  @Test func routeFocalPostIDOnlyUsesThePostTimelineOwner() {
    #expect(
      TimelinePageView.routeFocalPostID(
        QueryIdentity(account: owner.id, timeline: .post, owner: "focal"))
        == PostIdentity(postID: "focal"))
    #expect(
      TimelinePageView.routeFocalPostID(
        QueryIdentity(account: owner.id, timeline: .home, owner: "focal")) == nil)
    #expect(
      TimelinePageView.routeFocalPostID(
        QueryIdentity(account: owner.id, timeline: .post, owner: "")) == nil)
  }
}
