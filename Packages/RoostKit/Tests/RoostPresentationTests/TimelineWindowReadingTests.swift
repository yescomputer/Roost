import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostPlatform
import RoostProtocol
import RoostText
import Testing

@testable import RoostPersistence
@testable import RoostUI

private actor WindowPageSource: TimelineDataSource {
  private(set) var tickets: [TimelineLoadTicket] = []
  private(set) var released = 0
  private var failing = false
  func failReads() { failing = true }
  func fetch(_ ticket: TimelineLoadTicket) throws -> TimelineReadDelivery {
    tickets.append(ticket)
    if failing { throw URLError(.notConnectedToInternet) }
    // Only this synthetic server interprets its own opaque tokens. The client forwards them.
    let start = ticket.direction == .refresh ? 0 : Int(ticket.cursor?.token.dropFirst(5) ?? "") ?? 0
    let range = start..<(start + 30)
    let query = ticket.binding.query
    var delta = EntityDelta()
    delta.posts = range.map { PostPatch(id: PostIdentity(postID: "post-\($0)")) }
    let entries = range.map {
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "row-\($0)"), sortIndex: "wire-\($0)",
        content: .item(.post(.present(PostIdentity(postID: "post-\($0)")), repost: nil)))
    }
    return TimelineReadDelivery(
      batch: NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: query, direction: ticket.direction, instructions: [.add(entries)],
          cursors: [
            .bottom: .value(
              TimelineCursor(token: "page-\(range.upperBound)", context: "server-context"))
          ]), issues: []),
      lease: RequestLease(
        credential: CredentialRef(
          account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation), receivedAt: Date())
  }
  func validate(_ lease: RequestLease) throws { try Task.checkCancellation() }
  func release(_ lease: RequestLease) { released += 1 }
}

struct TimelineWindowReadingTests {
  private let owner = AccountRef(id: AccountID(userID: "window-reader-owner"), sessionGeneration: 1)
  private var query: QueryIdentity { QueryIdentity(account: owner.id, timeline: .bookmarks) }
  private func root() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  }

  @Test func coldReaderCanReturnThroughAnObservedBoundaryAndContinuePagination() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = WindowPageSource()
    let initialCache = try TimelineFileCache(root: root)
    let reader = TimelineReader(
      store: TimelineStore(), cache: initialCache, source: source)
    let binding = try await reader.open(slotID: UUID(), query: query, account: owner)
    for page in 0..<15 {
      if page > 0 {
        try await reader.viewport(
          ViewportAnchor(entryID: "row-\(page * 30 - 1)", offset: 11), binding: binding,
          observation: UInt64(page))
      }
      #expect(
        try await reader.loadWithCacheResult(page == 0 ? .refresh : .append, binding: binding)
          == .saved)
    }
    let before = try await reader.snapshot(binding)
    let checkpoint = try #require(before.state.earlierWindow)
    let projected = try await TimelineProjector().project(before)
    #expect(projected.count == 300 && projected.first?.windowGaps == ["row-150"])
    await reader.close(binding)
    await initialCache.close()
    let coldSource = WindowPageSource()
    let cold = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: coldSource)
    let restored = try await cold.open(slotID: UUID(), query: query, account: owner)
    #expect(try await cold.restore(restored) == .fresh)
    #expect(try await cold.snapshot(restored).state.earlierWindow == checkpoint)
    #expect(try await cold.loadWindow(restored) == .saved)
    let request = try #require(await coldSource.tickets.first)
    #expect(request.direction == checkpoint.direction && request.cursor == checkpoint.cursor)
    #expect(request.cursor?.context == "server-context")
    let returned = try await cold.snapshot(restored)
    #expect(
      returned.state.entries.count == 30
        && returned.state.entries.first?.id.entryID == checkpoint.entryID)
    #expect(try await cold.loadWithCacheResult(.append, binding: restored) == .saved)
    #expect(try await cold.snapshot(restored).state.entries.count == 60)
    #expect(await coldSource.released == 2)
    await cold.close(restored)
  }

  @Test func failedEarlierReadPreservesTheSavedWindowAndItsDisplayedGap() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = WindowPageSource()
    let initialCache = try TimelineFileCache(root: root)
    let reader = TimelineReader(
      store: TimelineStore(), cache: initialCache, source: source)
    let binding = try await reader.open(slotID: UUID(), query: query, account: owner)
    for page in 0..<11 {
      if page > 0 {
        try await reader.viewport(
          ViewportAnchor(entryID: "row-\(page * 30 - 1)", offset: 7), binding: binding,
          observation: UInt64(page))
      }
      _ = try await reader.loadWithCacheResult(page == 0 ? .refresh : .append, binding: binding)
    }
    let before = try await reader.snapshot(binding)
    await source.failReads()
    await #expect(throws: URLError.self) { try await reader.loadWindow(binding) }
    let after = try await reader.snapshot(binding)
    #expect(
      after.state.entries == before.state.entries
        && after.state.windowGaps == before.state.windowGaps)
    #expect(after.state.loads[.refresh] == .failed(.offline))
    #expect(await source.released == 11)
    await reader.close(binding)
    await initialCache.close()
    let cache = try TimelineFileCache(root: root)
    guard case .hit(let archived, _) = try await cache.read(query: query, owner: owner) else {
      Issue.record("Failed navigation destroyed the saved window")
      return
    }
    #expect(archived.entries == before.state.entries)
  }
  @Test func filteringTheFirstVisibleReplyKeepsTheWindowOmissionBeforeItsSuccessor() async throws {
    let owner = owner
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: "post-0")
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    func commit(_ ticket: TimelineLoadTicket, range: Range<Int>, first: Bool) async throws {
      var delta = EntityDelta()
      delta.posts = range.map { number in
        var post = PostPatch(id: PostIdentity(postID: "post-\(number)"))
        post.content = .value(
          .plain(
            TextDocument(
              rawText: number == 31 ? "Hidden boundary" : "Visible content", textRevision: "body",
              indexUnit: .unicodeScalar)))
        return post
      }
      let children = range.map {
        TimelineModuleItem(
          id: "child-\($0)",
          content: .post(.present(PostIdentity(postID: "post-\($0)")), repost: nil))
      }
      let instructions: [TimelineInstruction] =
        first
        ? [
          .add([
            TimelineEntry(
              id: EntryIdentity(query: query, entryID: "conversation"), sortIndex: "opaque",
              content: .module(children))
          ])
        ]
        : [.addToModule("conversation", children, prepend: false)]
      try await store.commit(
        NormalizedBatch(
          entities: delta,
          patch: TimelinePatch(
            query: query, direction: ticket.direction, instructions: instructions,
            cursors: [
              .showMore("conversation"): .value(TimelineCursor(token: "next-\(range.upperBound)"))
            ]), issues: []), ticket: ticket,
        lease: RequestLease(
          credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
          queryGeneration: ticket.generation))
    }
    try await commit(store.begin(.refresh, binding: binding), range: 0..<301, first: true)
    try await commit(
      store.begin(.module("conversation"), binding: binding), range: 301..<331, first: false)
    let snapshot = try await store.snapshot(binding)
    #expect(snapshot.state.windowGaps["conversation"] == ["child-31"])
    let filters = try FilterRuleSet.compile([
      FilterRule(
        id: "hide", order: 0,
        expression: FilterExpression(kind: .keyword, source: "Hidden boundary"))
    ]).get()
    let projected = try await TimelineProjector().project(snapshot, filters: filters)
    let row = try #require(projected.first)
    #expect(row.children.first?.id == "child-0" && row.children[1].id == "child-32")
    #expect(row.windowGaps == ["child-32"])
  }

}
