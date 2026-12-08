import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostUI

struct ProfileMediaGridTests {
  private let owner = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)

  private func row(_ id: String, filtered: Bool = false, available: Bool = true) -> TimelineEntryRow
  {
    let media = Media(
      id: .remote(id), kind: .image,
      previewURL: URL(string: "https://pbs.twimg.com/media/fixture.jpg"), alt: nil,
      width: 400, height: 600, durationMilliseconds: nil, variants: [])
    let post = PostRowModel(
      id: PostIdentity(postID: id), owner: owner, revision: 1,
      author: nil, text: nil, createdAt: nil, counts: [:], media: [media], quote: nil,
      repostedBy: nil, article: nil, available: available,
      filtered: filtered ? FilterNotice(rule: "rule", source: "local", summary: "word") : nil)
    return TimelineEntryRow(
      id: EntryIdentity(
        query: QueryIdentity(
          account: owner.id, timeline: .user,
          owner: "author", child: "media"), entryID: id), pinned: false,
      children: [TimelineChildRow(id: id, content: .post(post))], occurrences: [])
  }

  @Test func sectionsPreserveEveryEntryAndDoNotHideWarningsOrGapsInsideTiles() {
    var gap = row("gap")
    gap.windowGaps = ["gap"]
    let rows = [
      row("a"), row("b"), row("warn", filtered: true), row("c"), gap,
      row("unavailable", available: false), row("d"),
    ]
    let sections = ProfileMediaGridSection.sections(rows)
    #expect(sections.flatMap(\.rows) == rows)
    #expect(sections.map(\.tiled) == [true, false, true, false, false, true])
    #expect(sections[0].rows.map(\.id.entryID) == ["a", "b"])
    #expect(Set(sections.map(\.id)).count == sections.count)
  }

  @Test func modulesAndNonMediaContentKeepTheirFullWidthPresentation() {
    let tile = row("a")
    let module = TimelineEntryRow(
      id: tile.id, pinned: false,
      children: tile.children + [TimelineChildRow(id: "label", content: .label("Context"))],
      occurrences: [])
    #expect(!ProfileMediaGridSection.canTile(module))
    #expect(!ProfileMediaGridSection.canTileContents(module))
    #expect(ProfileMediaGridSection.sections([]).isEmpty)
  }

  @Test func mediaModuleTilesChildrenWithoutReplacingEntryOrOccurrenceIdentities() {
    let rows = [row("a"), row("b"), row("c"), row("d")]
    let module = TimelineEntryRow(
      id: rows[0].id, pinned: false, children: rows.flatMap(\.children),
      occurrences: rows.flatMap(\.occurrences), preservesContext: true)
    #expect(ProfileMediaGridSection.canTileContents(module))
    #expect(!ProfileMediaGridSection.canTile(module))
    let sections = ProfileMediaGridSection.sections([row("before"), module, row("after")])
    #expect(sections.map(\.tiled) == [true, false, true])
    #expect(sections[1].rows == [module])
    #expect(sections[1].rows[0].children.map(\.id) == ["a", "b", "c", "d"])
  }

  @Test func mediaModuleKeepsFilterWarningsAndWindowBoundariesFullWidth() {
    let plain = row("a")
    for special in [row("warning", filtered: true), row("missing", available: false)] {
      let module = TimelineEntryRow(
        id: plain.id, pinned: false, children: plain.children + special.children, occurrences: [])
      #expect(!ProfileMediaGridSection.canTileContents(module))
    }
    var gap = plain
    gap.windowGaps = ["a"]
    #expect(!ProfileMediaGridSection.canTileContents(gap))
    let empty = TimelineEntryRow(id: plain.id, pinned: false, children: [], occurrences: [])
    #expect(!ProfileMediaGridSection.canTileContents(empty))
  }

  @Test func warnedPostsAreNotTiledByTheProfileMediaGrid() {
    let media = Media(
      id: .remote("warned"), kind: .image,
      previewURL: URL(string: "https://pbs.twimg.com/media/fixture.jpg"), alt: nil,
      width: 400, height: 600, durationMilliseconds: nil, variants: [])
    var post = PostRowModel(
      id: PostIdentity(postID: "warned"), owner: owner, revision: 1, author: nil, text: nil,
      createdAt: nil, counts: [:], media: [media], quote: nil, repostedBy: nil, article: nil,
      available: true)
    post.mediaWarning = PostMediaWarning(title: "Content warning", text: "Synthetic")
    let entry = TimelineEntryRow(
      id: EntryIdentity(
        query: QueryIdentity(account: owner.id, timeline: .user, owner: "author", child: "media"),
        entryID: "warned"), pinned: false,
      children: [TimelineChildRow(id: "warned", content: .post(post))], occurrences: [])
    #expect(!ProfileMediaGridSection.canTileContents(entry))
    #expect(!ProfileMediaGridSection.canTile(entry))
  }
}
