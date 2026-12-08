import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostUI

struct NotificationGroupingTests {
  private let owner = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)
  private var query: QueryIdentity { QueryIdentity(account: owner.id, timeline: .notifications) }

  private func row(
    _ id: String, icon: String? = "heart_icon", target: String? = "post",
    actors: [String] = ["person"], unread: Bool? = nil, complete: Bool = true,
    query: QueryIdentity? = nil
  ) -> TimelineEntryRow {
    TimelineEntryRow(
      id: EntryIdentity(query: query ?? self.query, entryID: id), pinned: false,
      children: [
        TimelineChildRow(
          id: id,
          content: .notification(
            NotificationRowModel(
              text: AttributedString("Original server message"),
              target: target.map { PostIdentity(postID: $0) }, icon: icon,
              actors: actors.map {
                UserRowModel(
                  id: UserIdentity(userID: $0), name: $0, username: $0,
                  avatar: nil, bio: nil, followers: nil, following: nil, available: true)
              }, createdAt: Date(timeIntervalSince1970: 100), canGroupLocally: complete)))
      ], occurrences: [], unread: unread)
  }

  @Test func likeAndRepostGroupsKeepTheirTargetAndOriginalEntryAliases() throws {
    let rows = [
      row("a", actors: ["one"], unread: false),
      row("b", icon: "retweet_icon", actors: ["two"]),
      row("c", actors: ["three"], unread: true),
      row("d", target: "another", actors: ["four"]),
      row("e", icon: "retweet_icon", actors: ["five"]),
    ]
    let grouped = NotificationGrouping(rows)
    #expect(grouped.rows.map(\.id.entryID) == ["a", "b", "d"])
    #expect(grouped.aliases == ["c": "a", "e": "b"])
    #expect(grouped.rows[0].notificationSources == ["a", "c"])
    #expect(grouped.rows[0].unread == true && grouped.rows[1].unread == nil)
    guard case .notification(let notification) = grouped.rows[0].children[0].content else {
      Issue.record("Missing like group")
      return
    }
    #expect(notification.actors.map(\.id.userID) == ["one", "three"])
    #expect(notification.target == PostIdentity(postID: "post"))
    #expect(notification.createdAt == Date(timeIntervalSince1970: 100))
    #expect(rows.count == 5 && rows[0].notificationSources.isEmpty)
  }

  @Test func followsGroupByTypeButRepliesMentionsAndUnknownTypesStaySeparate() {
    let rows = [
      row("follow-a", icon: "person_icon", target: nil),
      row("reply-a", icon: "reply_icon"), row("reply-b", icon: "reply_icon"),
      row("mention-a", icon: "mention_icon"), row("mention-b", icon: "mention_icon"),
      row("unknown-a", icon: "future_icon"), row("unknown-b", icon: "future_icon"),
      row("follow-b", icon: "people_icon", target: nil, actors: ["another"]),
    ]
    let grouped = NotificationGrouping(rows)
    #expect(grouped.rows.map(\.id) == rows.dropLast().map(\.id))
    #expect(grouped.aliases == ["follow-b": "follow-a"])
  }

  @Test func serverGroupsAndIncompleteMetadataKeepTheirServerTextAndIdentity() {
    let rows = [
      row("server-a", actors: ["one", "two"]),
      row("server-b", actors: ["three", "four"]),
      row("missing-target-a", target: nil), row("missing-target-b", target: nil),
      row("missing-actor-a", actors: []), row("missing-actor-b", actors: []),
      row("multiple-targets-a", complete: false), row("multiple-targets-b", complete: false),
      row("follow-target-a", icon: "person_icon"), row("follow-target-b", icon: "person_icon"),
    ]
    let grouped = NotificationGrouping(rows)
    #expect(grouped.rows == rows && grouped.aliases.isEmpty)
  }

  @Test func localGroupsDoNotCrossAccountsOrQueriesAndCountDistinctPeople() {
    let other = QueryIdentity(account: AccountID(userID: "other"), timeline: .notifications)
    let rows = [row("a"), row("b"), row("other", query: other)]
    let grouped = NotificationGrouping(rows)
    #expect(grouped.rows.count == 2 && grouped.rows[1] == rows[2])
    guard case .notification(let notification) = grouped.rows[0].children[0].content else {
      Issue.record("Missing group")
      return
    }
    #expect(notification.actors.count == 1)
    #expect(String(notification.text.characters) == "Original server message")
    #expect(grouped.rows[0].notificationSources == ["a", "b"])
  }

  @Test func appendedPageAndColdReplayUseOneGroupWithoutChangingStoredEntries() async throws {
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    func commit(_ direction: LoadDirection, id: String, actor: String) async throws {
      let ticket = try await store.begin(direction, binding: binding)
      let entry = TimelineEntry(
        id: EntryIdentity(query: query, entryID: id), sortIndex: id == "newer" ? "20" : "10",
        content: .item(
          .notification(
            TimelineNotification(
              id: id, icon: "heart_icon", message: nil,
              targets: [.present(PostIdentity(postID: "post"))],
              actors: [UserIdentity(userID: actor)]))))
      try await store.commit(
        NormalizedBatch(
          entities: EntityDelta(),
          patch: TimelinePatch(
            query: query, direction: direction, instructions: [.add([entry])],
            cursors: [.bottom: .value(TimelineCursor(token: "older"))]), issues: []),
        ticket: ticket,
        lease: RequestLease(
          credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
          queryGeneration: ticket.generation))
    }
    try await commit(.refresh, id: "newer", actor: "one")
    try await commit(.append, id: "older", actor: "two")
    let snapshot = try await store.snapshot(binding)
    let raw = try await TimelineProjector().project(snapshot)
    let presentation = try await TimelinePresentation.prepare(
      TimelinePresentationInput(
        snapshot: snapshot, rawRows: raw, previousRows: [], previousLocalRows: [],
        previousState: nil, newPostEntries: [], noticeDismissed: false,
        options: .init(), searchText: ""))
    #expect(snapshot.state.entries.count == 2 && raw.count == 2)
    #expect(presentation.rows.count == 1 && presentation.aliases == ["older": "newer"])
    let archive = try await store.archive(binding)
    let restored = TimelineStore()
    let next = try await restored.bind(slotID: UUID(), query: query, account: owner)
    try await restored.replay(archive, ticket: restored.beginReplay(next))
    let replay = try await TimelineProjector().project(restored.snapshot(next))
    #expect(NotificationGrouping(replay).rows == presentation.rows)
    #expect(try await restored.snapshot(next).state.entries.count == 2)
  }
}
