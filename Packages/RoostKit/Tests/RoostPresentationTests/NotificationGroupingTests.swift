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
    query: QueryIdentity? = nil, createdAt: Date? = Date(timeIntervalSince1970: 100),
    contextText: AttributedString? = nil, url: URL? = nil,
    contextAppearance: PostAppearance? = nil, pinned: Bool = false,
    preservesContext: Bool = false, windowGaps: Set<String> = [],
    occurrences: [OccurrenceIdentity] = [], notificationSources: [String] = []
  ) -> TimelineEntryRow {
    TimelineEntryRow(
      id: EntryIdentity(query: query ?? self.query, entryID: id), pinned: pinned,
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
              }, createdAt: createdAt, contextText: contextText, url: url,
              contextAppearance: contextAppearance, canGroupLocally: complete)))
      ], occurrences: occurrences, unread: unread, preservesContext: preservesContext,
      windowGaps: windowGaps, notificationSources: notificationSources)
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

  @Test func largeInterleavedGroupsKeepActorOrderAndEverySource() {
    var input: [TimelineEntryRow] = []
    var expectedHotSources: [String] = []
    var expectedHotOccurrences: [OccurrenceIdentity] = []
    let solo = row(
      "solo-like", target: "solo-post", actors: ["solo-user"], unread: false,
      createdAt: Date(timeIntervalSince1970: 500), contextText: AttributedString("Solo context"),
      url: URL(string: "https://example.com/solo"),
      contextAppearance: PostAppearance(
        post: PostIdentity(postID: "solo-post"), context: .notification))

    for index in 0..<300 {
      let id = "like-\(index)"
      let occurrence = OccurrenceIdentity(
        entry: EntryIdentity(query: query, entryID: id),
        post: PostIdentity(postID: "hot-post"), sortIndex: "\(1000 - index)", childID: id)
      input.append(
        row(
          id, target: "hot-post", actors: ["user-\(index)"],
          unread: index == 150 ? true : (index.isMultiple(of: 2) ? false : nil),
          createdAt: Date(timeIntervalSince1970: Double(1000 - index)),
          contextText: AttributedString("Context \(index)"), occurrences: [occurrence]))
      expectedHotSources.append(id)
      expectedHotOccurrences.append(occurrence)

      if index == 0 {
        input.append(
          row(
            "repost-0", icon: "retweet_icon", target: "hot-post", actors: ["rp-0"], unread: false,
            createdAt: Date(timeIntervalSince1970: 950),
            contextText: AttributedString("Repost context")))
        input.append(row("reply-0", icon: "reply_icon", target: "hot-post", actors: ["replier"]))
      } else if index == 50 {
        input.append(
          row(
            "like-dup-0", target: "hot-post", actors: ["user-0"], unread: false,
            createdAt: Date(timeIntervalSince1970: 10)))
        expectedHotSources.append("like-dup-0")
        input.append(
          row(
            "follow-0", icon: "person_icon", target: nil, actors: ["f-0"], unread: false,
            createdAt: Date(timeIntervalSince1970: 800)))
        input.append(solo)
      } else if index == 120 {
        input.append(
          row(
            "repost-1", icon: "retweet_icon", target: "hot-post", actors: ["rp-1"], unread: false))
        input.append(
          row("follow-1", icon: "people_icon", target: nil, actors: ["f-1"], unread: false))
      } else if index == 200 {
        input.append(
          row("like-dup-7", target: "hot-post", actors: ["user-7"], unread: nil))
        expectedHotSources.append("like-dup-7")
        input.append(
          row("follow-dup", icon: "people_icon", target: nil, actors: ["f-0"], unread: false))
        input.append(
          row(
            "repost-2", icon: "retweet_icon", target: "hot-post", actors: ["rp-0"], unread: false))
      }
    }

    let grouped = NotificationGrouping(input)
    #expect(grouped.aliases.count == input.count - grouped.rows.count)
    #expect(expectedHotSources.dropFirst().allSatisfy { grouped.aliases[$0] == "like-0" })
    #expect(
      grouped.rows.map(\.id.entryID) == ["like-0", "repost-0", "reply-0", "follow-0", "solo-like"])
    #expect(grouped.rows[4] == solo)

    guard case .notification(let hot) = grouped.rows[0].children[0].content,
      case .notification(let repost) = grouped.rows[1].children[0].content,
      case .notification(let follow) = grouped.rows[3].children[0].content
    else {
      Issue.record("Missing expected grouped rows")
      return
    }
    #expect(hot.actors.map(\.id.userID) == (0..<300).map { "user-\($0)" })
    #expect(hot.text == AttributedString(String(localized: "\(300) people liked your post")))
    #expect(hot.createdAt == Date(timeIntervalSince1970: 1000))
    #expect(hot.contextText == AttributedString("Context 0"))
    #expect(grouped.rows[0].unread == true)
    #expect(grouped.rows[0].occurrences == expectedHotOccurrences)
    #expect(grouped.rows[0].notificationSources == expectedHotSources)
    #expect(grouped.aliases["like-299"] == "like-0")
    #expect(grouped.aliases["like-dup-0"] == "like-0")
    #expect(grouped.aliases["like-dup-7"] == "like-0")

    #expect(repost.actors.map(\.id.userID) == ["rp-0", "rp-1"])
    #expect(repost.text == AttributedString(String(localized: "\(2) people reposted your post")))
    #expect(repost.contextText == AttributedString("Repost context"))
    #expect(grouped.rows[1].unread == false)
    #expect(grouped.aliases["repost-1"] == "repost-0" && grouped.aliases["repost-2"] == "repost-0")

    #expect(follow.icon == "person_icon")
    #expect(follow.actors.map(\.id.userID) == ["f-0", "f-1"])
    #expect(follow.text == AttributedString(String(localized: "\(2) people followed you")))
    #expect(
      grouped.aliases["follow-1"] == "follow-0" && grouped.aliases["follow-dup"] == "follow-0")
  }

  @Test func unreadTriStateAndNonGroupableBoundariesInMixedTimelines() {
    let home = QueryIdentity(account: owner.id, timeline: .home)
    let homeRows = [
      row("home-0", actors: ["u0"], query: home),
      row("home-1", actors: ["u1"], query: home),
    ]
    let homeGrouped = NotificationGrouping(homeRows)
    #expect(homeGrouped.rows == homeRows && homeGrouped.aliases.isEmpty)

    let multiChild = TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: "multi-child"), pinned: false,
      children: [
        row("mc-0", target: "t-boundary", actors: ["a"]).children[0],
        row("mc-1", target: "t-boundary", actors: ["b"]).children[0],
      ], occurrences: [])

    let mixed: [TimelineEntryRow] = [
      // Non-notification first row must never bypass grouping of later notification rows.
      row("home-lead", target: "t-ff", actors: ["h0"], query: home),
      row("ff-0", target: "t-ff", actors: ["u0"], unread: false),
      row("ff-1", target: "t-ff", actors: ["u1"], unread: false),
      row("fn-0", target: "t-fn", actors: ["u0"], unread: false),
      row("fn-1", target: "t-fn", actors: ["u1"], unread: nil),
      row("nf-0", target: "t-nf", actors: ["u0"], unread: nil),
      row("nf-1", target: "t-nf", actors: ["u1"], unread: false),
      row("nn-0", target: "t-nn", actors: ["u0"], unread: nil),
      row("nn-1", target: "t-nn", actors: ["u1"], unread: nil),
      row("fnt-0", target: "t-fnt", actors: ["u0"], unread: false),
      row("fnt-1", target: "t-fnt", actors: ["u1"], unread: nil),
      row("fnt-2", target: "t-fnt", actors: ["u2"], unread: true),
      row("ntf-0", target: "t-ntf", actors: ["u0"], unread: nil),
      row("ntf-1", target: "t-ntf", actors: ["u1"], unread: true),
      row("ntf-2", target: "t-ntf", actors: ["u2"], unread: false),
      row("pinned", target: "t-boundary", actors: ["p0"], pinned: true),
      row("context", target: "t-boundary", actors: ["c0"], preservesContext: true),
      row("gapped", target: "t-boundary", actors: ["g0"], windowGaps: ["gap"]),
      multiChild,
      row(
        "preset-0", target: "t-preset", actors: ["u0"], unread: false,
        notificationSources: ["wire-0", "wire-1"]),
      row("preset-1", target: "t-preset", actors: ["u1"], unread: false),
    ]

    let grouped = NotificationGrouping(mixed)
    #expect(grouped.aliases.count == mixed.count - grouped.rows.count)
    #expect(
      grouped.rows.map(\.id.entryID) == [
        "home-lead", "ff-0", "fn-0", "nf-0", "nn-0", "fnt-0", "ntf-0",
        "pinned", "context", "gapped", "multi-child", "preset-0",
      ])
    #expect(grouped.rows[1].unread == false)
    #expect(grouped.rows[2].unread == nil)
    #expect(grouped.rows[3].unread == nil)
    #expect(grouped.rows[4].unread == nil)
    #expect(grouped.rows[5].unread == true)
    #expect(grouped.rows[6].unread == true)
    #expect(grouped.rows[11].notificationSources == ["wire-0", "wire-1", "preset-1"])
    #expect(grouped.aliases["ff-1"] == "ff-0")
    #expect(grouped.aliases["preset-1"] == "preset-0")
  }
}
