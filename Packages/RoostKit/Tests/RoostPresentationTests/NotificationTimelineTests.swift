import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import RoostUI
import Testing

/// Local client coverage. Nonempty live notifications and Bottom pagination remain unsampled.
struct NotificationTimelineTests {
  private let account = AccountRef(
    id: AccountID(userID: "notification-reader"), sessionGeneration: 1)
  private var query: QueryIdentity {
    QueryIdentity(account: account.id, timeline: .notifications)
  }

  @Test func notificationsKeepSeparateRowsAndLinkedTextAcrossCacheReplay() async throws {
    let store = TimelineStore()
    let binding = try await bind(store)
    let ticket = try await store.begin(.refresh, binding: binding)
    try await commit(store, ticket, entries: [notification("a"), notification("b", sort: "10")])
    let snapshot = try await store.snapshot(binding)
    #expect(snapshot.state.entries.map(\.id.entryID) == ["a", "b"])
    #expect(snapshot.posts.count == 1)
    #expect(snapshot.state.issues.isEmpty)
    #expect(snapshot.state.unreadEntries == ["a": true, "b": false])
    let rows = try await TimelineProjector().project(snapshot)
    try checkRows(rows, ids: ["a", "b"])

    let archive = try await store.archive(binding)
    let decoded = try JSONDecoder().decode(
      TimelineArchive.self, from: JSONEncoder().encode(archive))
    let restored = TimelineStore()
    let restoredBinding = try await bind(restored)
    let replay = try await restored.beginReplay(restoredBinding)
    try await restored.replay(decoded, ticket: replay)
    let replayed = try await restored.snapshot(restoredBinding)
    #expect(replayed.posts.count == 1)
    #expect(replayed.state.unreadEntries == snapshot.state.unreadEntries)
    #expect(try await TimelineProjector().project(replayed).map(\.unread) == [true, false])
    try checkRows(try await TimelineProjector().project(replayed), ids: ["a", "b"])
  }

  @Test func syntheticPaginationDeduplicatesEntriesAndStopsAnUnchangedCursor() async throws {
    let store = TimelineStore()
    let binding = try await bind(store)
    let refresh = try await store.begin(.refresh, binding: binding)
    try await commit(
      store, refresh, entries: [notification("a"), notification("b"), cursor("Bottom", "older-1")])
    let append = try await store.begin(.append, binding: binding)
    #expect(append.cursor?.token == "older-1")
    try await commit(
      store, append,
      entries: [notification("b"), notification("c"), cursor("Bottom", "older-2")])
    let page = try await store.snapshot(binding)
    #expect(page.state.entries.map(\.id.entryID) == ["a", "b", "c"])
    #expect(page.state.cursors[.bottom]?.token == "older-2")
    #expect(page.state.loads[.append] == .idle)
    try checkRows(try await TimelineProjector().project(page), ids: ["a", "b", "c"])

    let last = try await store.begin(.append, binding: binding)
    try await commit(store, last, entries: [cursor("Bottom", "older-2")])
    let ended = try await store.snapshot(binding)
    #expect(ended.state.entries == page.state.entries)
    #expect(ended.state.loads[.append] == .exhausted)
    await #expect(throws: TimelineError.self) { try await store.begin(.append, binding: binding) }
  }

  @Test func fullEmptyRefreshClearsOldRowsWithoutInventingAnOlderPage() async throws {
    let store = TimelineStore()
    let binding = try await bind(store)
    let first = try await store.begin(.refresh, binding: binding)
    try await commit(store, first, entries: [notification("old"), cursor("Bottom", "older")])
    let refresh = try await store.begin(.refresh, binding: binding)
    try await commit(store, refresh, entries: [cursor("Top", "newest")])
    let empty = try await store.snapshot(binding)
    #expect(empty.state.entries.isEmpty)
    #expect(empty.state.cursors[.top]?.token == "newest")
    #expect(empty.state.cursors[.bottom] == nil)
    #expect(try await TimelineProjector().project(empty).isEmpty)
    await #expect(throws: TimelineError.self) { try await store.begin(.append, binding: binding) }
    #expect(empty.state.issues.isEmpty)
    #expect(empty.state.unreadEntries.isEmpty)
  }

  @Test func lateOlderPageCannotRepopulateAfterANewerRefresh() async throws {
    let store = TimelineStore()
    let binding = try await bind(store)
    let first = try await store.begin(.refresh, binding: binding)
    try await commit(store, first, entries: [notification("old"), cursor("Bottom", "older")])
    let delayed = try await store.begin(.append, binding: binding)
    let refresh = try await store.begin(.refresh, binding: binding)
    try await commit(store, refresh, entries: [notification("current")])
    await #expect(throws: OwnershipError.self) {
      try await commit(store, delayed, entries: [notification("stale")])
    }
    #expect(try await store.snapshot(binding).state.entries.map(\.id.entryID) == ["current"])
  }

  @Test func unreadComparisonKeepsLargeIndicesAndLeadingZeroesExact() async throws {
    let store = TimelineStore()
    let binding = try await bind(store)
    let load = try await store.begin(.refresh, binding: binding)
    try await commit(
      store, load,
      entries: [
        notification("newer", sort: "99999999999999999999999999999999999999"),
        notification("equal", sort: "00090071992547409931234"),
        notification("older", sort: "90071992547409931233"),
        notification("unknown", sort: "opaque-index"),
      ], controls: [unreadBoundary("90071992547409931234")])
    let state = try await store.snapshot(binding).state
    #expect(state.unreadEntries == ["newer": true, "equal": false, "older": false])
    #expect(state.entries[1].sortIndex == "00090071992547409931234")
  }

  @Test func appendWithoutUnreadControlsDoesNotApplyAnOldBoundaryToNewRows() async throws {
    let store = TimelineStore()
    let binding = try await bind(store)
    let first = try await store.begin(.refresh, binding: binding)
    try await commit(store, first, entries: [notification("a"), cursor("Bottom", "older")])
    let next = try await store.begin(.append, binding: binding)
    try await commit(store, next, entries: [notification("b", sort: "30")], controls: [])
    let state = try await store.snapshot(binding).state
    #expect(state.unreadEntries == ["a": true])
    #expect(
      try await TimelineProjector().project(store.snapshot(binding)).map(\.unread)
        == [true, nil])
  }

  @Test func unreadInstructionsReplaceTheCurrentSetAndClearCacheResetsIt() throws {
    func entry(_ id: String, index: String) -> TimelineEntry {
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: id), sortIndex: index,
        content: .item(
          .notification(TimelineNotification(id: id, icon: nil, message: nil, targets: []))))
    }
    func apply(_ instructions: [TimelineInstruction], to state: TimelineState) throws
      -> TimelineState
    {
      try TimelineReducer.apply(
        TimelinePatch(query: query, direction: .refresh, instructions: instructions), to: state)
    }
    var state = try apply(
      [.markUnreadGreaterThan("10"), .add([entry("a", index: "20")])],
      to: TimelineState(query: query))
    #expect(state.unreadEntries.isEmpty)
    state = try apply([.markUnreadGreaterThan("10")], to: state)
    #expect(state.unreadEntries == ["a": true])
    state = try apply([.add([entry("b", index: "30")]), .markUnreadGreaterThan("25")], to: state)
    #expect(state.unreadEntries == ["a": false, "b": true])
    let gap = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "gap"), sortIndex: "99",
      content: .item(.cursor(.gap("gap"), TimelineCursor(token: "synthetic-gap"))))
    state = try apply([.add([gap]), .markUnreadGreaterThan("25")], to: state)
    #expect(state.unreadEntries == ["a": false, "b": true])
    state = try apply([.clearUnread], to: state)
    #expect(state.unreadEntries == ["a": false, "b": false])
    state = try apply([.remove(["a"])], to: state)
    #expect(state.unreadEntries == ["b": false])
    state = try apply([.clear, .add([entry("c", index: "40")])], to: state)
    #expect(state.unreadEntries.isEmpty)
  }

  @Test(arguments: ["[redacted]", "-1", " 12", "１２", ""])
  func malformedBoundaryLeavesReadStateUnknown(_ boundary: String) async throws {
    let store = TimelineStore()
    let binding = try await bind(store)
    let first = try await store.begin(.refresh, binding: binding)
    try await commit(
      store, first, entries: [notification("a")],
      controls: [
        .object(["type": .string("TimelineClearEntriesUnreadState")]), unreadBoundary(boundary),
      ])
    let snapshot = try await store.snapshot(binding)
    #expect(snapshot.state.unreadEntries.isEmpty)
    #expect(snapshot.state.issues.count == 1)
    #expect(snapshot.state.issues.first?.reason == .invalidItem)
    #expect(try await TimelineProjector().project(snapshot).first?.unread == nil)
  }

  @Test func archiveRejectsUnreadStateForUnknownEntries() async throws {
    let store = TimelineStore()
    let binding = try await bind(store)
    let first = try await store.begin(.refresh, binding: binding)
    try await commit(store, first, entries: [notification("a")])
    let archive = try await store.archive(binding)
    var json = try #require(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(archive))
        as? [String: Any])
    json["unreadEntries"] = ["another-query-entry": true]
    let invalid = try JSONDecoder().decode(
      TimelineArchive.self,
      from: JSONSerialization.data(withJSONObject: json))
    #expect(throws: TimelineError.self) { try invalid.validate() }
  }

  private func unreadBoundary(_ value: String) -> JSONValue {
    .object([
      "type": .string("TimelineMarkEntriesUnreadGreaterThanSortIndex"),
      "sort_index": .string(value),
    ])
  }

  private func bind(_ store: TimelineStore) async throws -> TimelineBinding {
    try await store.bind(slotID: UUID(), query: query, account: account)
  }

  private func checkRows(_ rows: [TimelineEntryRow], ids: [String]) throws {
    #expect(rows.map(\.id.entryID) == ids)
    for row in rows {
      #expect(row.occurrences.isEmpty)
      guard case .notification(let notification) = row.children.first?.content else {
        Issue.record("The notification was not projected")
        continue
      }
      #expect(String(notification.text.characters) == "Reader liked your post")
      #expect(notification.target == PostIdentity(postID: "shared-target"))
      let link = try #require(URL(string: "roost://user?id=actor&name="))
      #expect(notification.text.runs.contains { $0.link == link })
    }
  }

  private func notification(_ id: String, sort: String = "20") -> JSONValue {
    .object([
      "entryId": .string(id), "sortIndex": .string(sort),
      "content": .object([
        "entryType": .string("TimelineTimelineItem"),
        "itemContent": .object([
          "__typename": .string("TimelineNotification"), "id": .string("notification-" + id),
          "rich_message": .object([
            "text": .string("Reader liked your post"),
            "entities": .array([
              .object([
                "from_index": .integer(0), "to_index": .integer(6),
                "ref": .object([
                  "__typename": .string("TimelineRichTextUser"),
                  "user_results": .object(["rest_id": .string("actor")]),
                ]),
              ])
            ]),
          ]),
          "target_tweets_results": .array([
            .object([
              "result": .object([
                "__typename": .string("Tweet"), "rest_id": .string("shared-target"),
                "legacy": .object(["full_text": .string("Target")]),
              ])
            ])
          ]),
        ]),
      ]),
    ])
  }

  private func cursor(_ kind: String, _ token: String) -> JSONValue {
    .object([
      "entryId": .string("cursor-" + kind), "sortIndex": .string("opaque-sort"),
      "content": .object([
        "entryType": .string("TimelineTimelineCursor"), "cursorType": .string(kind),
        "value": .string(token),
      ]),
    ])
  }

  private func commit(
    _ store: TimelineStore, _ ticket: TimelineLoadTicket, entries: [JSONValue],
    controls: [JSONValue]? = nil
  ) async throws {
    let response: JSONValue = .object([
      "instructions": .array(
        [.object(["type": .string("TimelineAddEntries"), "entries": .array(entries)])]
          + (controls ?? [
            .object(["type": .string("TimelineClearEntriesUnreadState")]),
            unreadBoundary("15"),
          ]))
    ])
    let batch = try await TimelineResponseShape.urtSnapshot.normalize(
      response,
      profile: NormalizationProfile(
        name: "synthetic-notifications", version: 1, timelinePath: [], indexUnit: .unicodeScalar),
      context: NormalizationContext(
        query: query, direction: ticket.direction, responseRevision: ticket.requestID.uuidString))
    let lease = RequestLease(
      credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: ticket.generation)
    try await store.commit(batch, ticket: ticket, lease: lease)
  }
}
