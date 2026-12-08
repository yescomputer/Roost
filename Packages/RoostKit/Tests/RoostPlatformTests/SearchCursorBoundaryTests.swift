import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPlatform
import RoostProtocol
import Testing

@MainActor @Suite(.serialized) struct SearchCursorBoundaryTests {
  enum Surface: CaseIterable, Sendable { case lists, all, mentions, bookmarks }
  enum Boundary: CaseIterable, Sendable {
    case next, terminate, terminateBoth, emptyNext, cursorOnly, missing, sameCursor, twoCycle
    case duplicatePage
  }
  @Test(arguments: Surface.allCases, Boundary.allCases)
  func productionPaginationKeepsQueryCursorsAndStopsTerminalOrRepeatedBoundaries(
    _ surface: Surface, _ boundary: Boundary
  ) async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let query = QueryIdentity(
      account: s.base.owner.id,
      timeline: surface == .lists ? .search : surface == .bookmarks ? .bookmarks : .notifications,
      child: surface == .lists
        ? "list" : surface == .mentions ? "mentions" : surface == .bookmarks ? "search" : nil,
      filter: surface == .lists || surface == .bookmarks ? "SYNTHETIC" : "")
    let transport = SearchShapeTransport(.object([:]))
    let context = try s.contextForTest(transport)
    let source = LiveTimelineDataSource(context: context, catalog: ReviewedTimelineCatalog())
    let browser = try #require(s.base.accounts.browserProfile(for: s.base.owner))
    let profile = try #require(ReviewedTimelineCatalog().profile(for: query, browser: browser))
    let store = TimelineStore(observations: context.observations)
    let binding = try await store.bind(slotID: UUID(), query: query, account: s.base.owner)
    func load(_ direction: LoadDirection, cursor: String?, terminal: String? = nil) async throws {
      let content: JSONValue =
        surface == .lists
        ? .object([
          "itemType": .string("TimelineTwitterList"),
          "list": SearchListReadTransport.list(owner: s.base.owner),
        ])
        : .object([
          "itemType": .string("TimelineNotification"), "id": .string("SYNTHETIC-note"),
          "rich_message": .object(["text": .string("SYNTHETIC notification")]),
        ])
      let item =
        surface == .bookmarks
        ? ProfileTimelineWire.item(
          ProfileTimelineWire.tweet("SYNTHETIC-post", author: "SYNTHETIC-author")) : content
      var entries: [JSONValue] =
        direction == .refresh || boundary == .duplicatePage
        ? [
          .object([
            "entryId": .string("SYNTHETIC-entry"), "sortIndex": .string("5"),
            "content": .object([
              "entryType": .string("TimelineTimelineItem"), "itemContent": item,
            ]),
          ])
        ] : []
      if let cursor {
        entries.append(
          .object([
            "entryId": .string("cursor-bottom"), "sortIndex": .string("1"),
            "content": .object([
              "entryType": .string("TimelineTimelineCursor"), "cursorType": .string("Bottom"),
              "value": .string(cursor),
            ]),
          ]))
      }
      var instructions: [JSONValue] = [
        .object(["type": .string("TimelineAddEntries"), "entries": .array(entries)])
      ]
      if let terminal {
        instructions.append(
          .object(["type": .string("TimelineTerminateTimeline"), "direction": .string(terminal)]))
      }
      var root: JSONValue = .object(["instructions": .array(instructions)])
      for key in profile.normalization.timelinePath.reversed() { root = .object([key: root]) }
      await transport.replace(.object(["data": root]))
      let ticket = try await store.begin(direction, binding: binding)
      let delivered = try await source.fetch(ticket)
      try await source.validate(delivered.lease)
      try await store.commit(delivered.batch, ticket: ticket, lease: delivered.lease)
      await source.release(delivered.lease)
    }
    try await load(.refresh, cursor: "SYNTHETIC-cursor-A")
    let same = [.sameCursor, .cursorOnly, .duplicatePage].contains(boundary)
    try await load(
      .append,
      cursor: boundary == .missing || boundary == .terminate
        ? nil : same ? "SYNTHETIC-cursor-A" : "SYNTHETIC-cursor-B",
      // X ends an empty user search page with a fresh cursor and a TopAndBottom terminate.
      terminal: boundary == .terminate
        ? "Bottom" : boundary == .terminateBoth ? "TopAndBottom" : nil)
    if boundary == .twoCycle { try await load(.append, cursor: "SYNTHETIC-cursor-A") }
    let snapshot = try await store.snapshot(binding)
    if [.terminate, .terminateBoth, .twoCycle].contains(boundary) || same {
      #expect(snapshot.state.loads[.append] == .exhausted)
    }
    #expect(snapshot.state.entries.count == 1)
    let sent = await transport.requests
    let values = try sent.map { request in
      try JSONValue.parse(
        Data(
          (URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first {
            $0.name == "variables"
          }?.value ?? "{}").utf8))
    }
    #expect(values[0].at(["cursor"]) == nil)
    #expect(values[1].at(["cursor"])?.stringValue == "SYNTHETIC-cursor-A")
    if surface == .lists {
      #expect(
        values[0].at(["product"])?.stringValue == "Lists"
          && values[0].at(["withGrokTranslatedBio"])?.boolValue == false)
    } else {
      #expect(
        values[0].at(["count"])?.integerValue == 20
          && values[1].at(["count"])?.integerValue == (surface == .bookmarks ? 20 : 40))
    }
  }
}
