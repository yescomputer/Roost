import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

struct ListPeopleProjectionTests {
  private let owner = AccountRef(id: AccountID(userID: "owner-1"), sessionGeneration: 1)
  private let otherSession = AccountRef(id: AccountID(userID: "owner-1"), sessionGeneration: 2)
  private let otherAccount = AccountRef(id: AccountID(userID: "owner-2"), sessionGeneration: 1)

  private func makeUser(_ index: Int, name: String? = nil, username: String? = nil) -> UserRowModel
  {
    UserRowModel(
      id: UserIdentity(userID: "user-\(index)"),
      name: name ?? "Member \(index)",
      username: username ?? "member_\(index)",
      avatar: nil, bio: nil, followers: nil, following: nil, available: true)
  }

  private func makeUserRows(query: QueryIdentity, users: [UserRowModel]) -> [TimelineEntryRow] {
    users.enumerated().map { index, user in
      TimelineEntryRow(
        id: EntryIdentity(query: query, entryID: "entry-\(index)"),
        pinned: false,
        children: [TimelineChildRow(id: "child-\(index)", content: .user(user))],
        occurrences: [])
    }
  }

  private func baseKey(
    query: QueryIdentity,
    owner: AccountRef? = nil,
    list: String = "list-1",
    memberDirectory: Bool = true,
    owns: Bool = true,
    rowsRevision: UInt64 = 1,
    renderingID: UUID
  ) -> ListPeopleProjection.BaseKey {
    ListPeopleProjection.BaseKey(
      query: query, owner: owner ?? self.owner, list: list, memberDirectory: memberDirectory,
      owns: owns, rowsRevision: rowsRevision, renderingID: renderingID)
  }

  @Test func firstFrameMemberDirectoryShowsAllLoadedMembersAndPublishesBaseKnownMembers() throws {
    let query = QueryIdentity(account: owner.id, timeline: .listMembers, owner: "list-1")
    let rows = makeUserRows(query: query, users: (0..<300).map { makeUser($0) })
    var projection = ListPeopleProjection()

    let overrides = ListPeopleProjection.overrides(
      for: "list-1", owner: owner, managerOwner: owner, membership: [:])
    let result = projection.resolve(
      baseKey: baseKey(query: query, renderingID: UUID()),
      localSearch: "", overrides: overrides, rows: { rows })

    #expect(result.visible.count == 300)
    #expect(result.visible.first?.id == UserIdentity(userID: "user-0"))
    #expect(result.visible.last?.id == UserIdentity(userID: "user-299"))
    let known = try #require(result.knownMembers)
    #expect(known.members.count == 300)
    #expect(
      ListPeopleProjection.isMember(
        UserIdentity(userID: "user-150"), list: "list-1", owner: owner,
        overrides: overrides, knownMembers: known))
  }

  @Test func localSearchFiltersDisplayedMembersWithoutShrinkingKnownMembers() throws {
    let query = QueryIdentity(account: owner.id, timeline: .listMembers, owner: "list-1")
    var users = (0..<300).map { makeUser($0) }
    users[42] = makeUser(42, name: "Café Álîce", username: "roost_special")
    users[99] = makeUser(99, name: "Plain Name", username: "cafe_handle")
    let rows = makeUserRows(query: query, users: users)
    let key = baseKey(query: query, renderingID: UUID())
    var projection = ListPeopleProjection()

    let byName = projection.resolve(
      baseKey: key, localSearch: "cafe", overrides: nil, rows: { rows })
    #expect(
      byName.visible.map(\.id) == [
        UserIdentity(userID: "user-42"), UserIdentity(userID: "user-99"),
      ])
    let known = try #require(byName.knownMembers)
    #expect(known.members.count == 300)
    #expect(known.contains(UserIdentity(userID: "user-0"), list: "list-1", owner: owner))

    let byHandle = projection.resolve(
      baseKey: key, localSearch: "ROOST_SPECIAL", overrides: nil, rows: { rows })
    #expect(byHandle.visible.map(\.id) == [UserIdentity(userID: "user-42")])

    let noMatch = projection.resolve(
      baseKey: key, localSearch: "does-not-exist", overrides: nil, rows: { rows })
    #expect(noMatch.visible.isEmpty)
    #expect(noMatch.knownMembers?.members.count == 300)
  }

  @Test func removalRollbackAndAdditionUpdateVisibilityAndMembership() throws {
    let query = QueryIdentity(account: owner.id, timeline: .listMembers, owner: "list-1")
    let rows = makeUserRows(query: query, users: (0..<5).map { makeUser($0) })
    let key = baseKey(query: query, renderingID: UUID())
    let target = UserIdentity(userID: "user-2")
    let addedElsewhere = UserIdentity(userID: "user-999")
    var projection = ListPeopleProjection()

    let initial = projection.resolve(baseKey: key, localSearch: "", overrides: nil, rows: { rows })
    let known = try #require(initial.knownMembers)
    #expect(initial.visible.count == 5)

    // Explicit false hides the user in the directory and marks Add in Suggested/Find.
    let removed = ListPeopleProjection.overrides(
      for: "list-1", owner: owner, managerOwner: owner, membership: ["list-1": [target: false]])
    let afterRemove = projection.resolve(
      baseKey: key, localSearch: "", overrides: removed, rows: { rows })
    #expect(afterRemove.visible.count == 4)
    #expect(!afterRemove.visible.contains(where: { $0.id == target }))
    #expect(
      !ListPeopleProjection.isMember(
        target, list: "list-1", owner: owner, overrides: removed, knownMembers: known))

    // Rollback to nil restores visibility and Suggested/Find membership immediately.
    let rolledBack = ListPeopleProjection.overrides(
      for: "list-1", owner: owner, managerOwner: owner, membership: ["list-1": [:]])
    let afterRollback = projection.resolve(
      baseKey: key, localSearch: "", overrides: rolledBack, rows: { rows })
    #expect(afterRollback.visible.count == 5)
    #expect(afterRollback.visible.contains(where: { $0.id == target }))
    #expect(
      ListPeopleProjection.isMember(
        target, list: "list-1", owner: owner, overrides: rolledBack, knownMembers: known))

    // Explicit addition marks an unloaded user as Added without changing base rows.
    let added = ListPeopleProjection.overrides(
      for: "list-1", owner: owner, managerOwner: owner,
      membership: ["list-1": [addedElsewhere: true]])
    #expect(
      ListPeopleProjection.isMember(
        addedElsewhere, list: "list-1", owner: owner, overrides: added, knownMembers: known))
  }

  @Test func confirmedAdditionsProjectImmediatelyDeduplicateServerRowsSurviveLagAndSearchLocally()
    throws
  {
    let query = QueryIdentity(account: owner.id, timeline: .listMembers, owner: "list-1")
    let renderingID = UUID()
    let addedUser = makeUser(99, name: "Café Newcomer", username: "new_member_handle")
    let existingUser = makeUser(1, name: "Existing", username: "existing_handle")
    var projection = ListPeopleProjection()

    // 1. Empty directory + confirmed addition projects immediately at the top.
    let overrides = ListPeopleProjection.overrides(
      for: "list-1", owner: owner, managerOwner: owner,
      membership: ["list-1": [addedUser.id: true]])
    let scopedAdded = ListPeopleProjection.addedMembers(
      for: "list-1", owner: owner, managerOwner: owner,
      added: ["list-1": [addedUser]], overrides: overrides)
    let afterAdd = projection.resolve(
      baseKey: baseKey(query: query, rowsRevision: 1, renderingID: renderingID),
      localSearch: "", overrides: overrides, addedMembers: scopedAdded, rows: { [] })
    #expect(afterAdd.visible == [addedUser])

    // 2. Local search finds the newly added member by name and username.
    let searchByName = projection.resolve(
      baseKey: baseKey(query: query, rowsRevision: 1, renderingID: renderingID),
      localSearch: "cafe", overrides: overrides, addedMembers: scopedAdded, rows: { [] })
    #expect(searchByName.visible == [addedUser])
    let searchByHandle = projection.resolve(
      baseKey: baseKey(query: query, rowsRevision: 1, renderingID: renderingID),
      localSearch: "NEW_MEMBER", overrides: overrides, addedMembers: scopedAdded, rows: { [] })
    #expect(searchByHandle.visible == [addedUser])
    let searchMiss = projection.resolve(
      baseKey: baseKey(query: query, rowsRevision: 1, renderingID: renderingID),
      localSearch: "nomatch", overrides: overrides, addedMembers: scopedAdded, rows: { [] })
    #expect(searchMiss.visible.isEmpty)

    // 3. Lagging server refresh (still missing addedUser) keeps the confirmed member visible.
    let lagRows = makeUserRows(query: query, users: [existingUser])
    let afterLagRefresh = projection.resolve(
      baseKey: baseKey(query: query, rowsRevision: 2, renderingID: renderingID),
      localSearch: "", overrides: overrides, addedMembers: scopedAdded, rows: { lagRows })
    #expect(afterLagRefresh.visible == [addedUser, existingUser])

    // 4. Authoritative server refresh containing addedUser replaces local copy with no duplicates.
    let serverVersion = makeUser(99, name: "Server Name", username: "server_handle")
    let authoritativeRows = makeUserRows(query: query, users: [existingUser, serverVersion])
    let afterServerSync = projection.resolve(
      baseKey: baseKey(query: query, rowsRevision: 3, renderingID: renderingID),
      localSearch: "", overrides: overrides, addedMembers: scopedAdded, rows: { authoritativeRows })
    #expect(afterServerSync.visible == [existingUser, serverVersion])
    #expect(afterServerSync.visible.filter { $0.id == addedUser.id }.count == 1)

    // 5. Removing the added member hides it immediately from both lag and authoritative states.
    let removedOverrides = ListPeopleProjection.overrides(
      for: "list-1", owner: owner, managerOwner: owner,
      membership: ["list-1": [addedUser.id: false]])
    let addedAfterRemove = ListPeopleProjection.addedMembers(
      for: "list-1", owner: owner, managerOwner: owner,
      added: ["list-1": [addedUser]], overrides: removedOverrides)
    #expect(addedAfterRemove.isEmpty)
    let afterRemove = projection.resolve(
      baseKey: baseKey(query: query, rowsRevision: 2, renderingID: renderingID),
      localSearch: "", overrides: removedOverrides, addedMembers: addedAfterRemove,
      rows: { lagRows })
    #expect(afterRemove.visible == [existingUser])

    // 6. Rolled-back add (override == nil) never projects even if stale added rows exist.
    let rolledBack = ListPeopleProjection.addedMembers(
      for: "list-1", owner: owner, managerOwner: owner,
      added: ["list-1": [addedUser]], overrides: [:])
    #expect(rolledBack.isEmpty)

    // 7. Cross-list, cross-account, and cross-session scoping never leaks addedMembers.
    #expect(
      ListPeopleProjection.addedMembers(
        for: "list-2", owner: owner, managerOwner: owner,
        added: ["list-1": [addedUser]], overrides: overrides
      ).isEmpty)
    #expect(
      ListPeopleProjection.addedMembers(
        for: "list-1", owner: otherAccount, managerOwner: owner,
        added: ["list-1": [addedUser]], overrides: overrides
      ).isEmpty)
    #expect(
      ListPeopleProjection.addedMembers(
        for: "list-1", owner: otherSession, managerOwner: owner,
        added: ["list-1": [addedUser]], overrides: overrides
      ).isEmpty)
  }

  @MainActor
  @Test func crossListAccountAndSessionChangesNeverLeak() throws {
    let query1 = QueryIdentity(account: owner.id, timeline: .listMembers, owner: "list-1")
    let query2 = QueryIdentity(account: owner.id, timeline: .listMembers, owner: "list-2")
    let user = makeUser(0)
    let rows = makeUserRows(query: query1, users: [user])
    let renderingID = UUID()
    var projection = ListPeopleProjection()

    let loaded = projection.resolve(
      baseKey: baseKey(query: query1, renderingID: renderingID),
      localSearch: "", overrides: nil, rows: { rows })
    let known = try #require(loaded.knownMembers)
    #expect(known.contains(user.id, list: "list-1", owner: owner))
    #expect(!known.contains(user.id, list: "list-2", owner: owner))
    #expect(!known.contains(user.id, list: "list-1", owner: otherAccount))
    #expect(!known.contains(user.id, list: "list-1", owner: otherSession))

    let staleMembership: [String: [UserIdentity: Bool]] = ["list-1": [user.id: false]]
    #expect(
      ListPeopleProjection.overrides(
        for: "list-1", owner: otherAccount, managerOwner: owner, membership: staleMembership)
        == nil)
    #expect(
      ListPeopleProjection.overrides(
        for: "list-1", owner: otherSession, managerOwner: owner, membership: staleMembership)
        == nil)
    #expect(
      ListPeopleProjection.overrides(
        for: "list-2", owner: owner, managerOwner: owner, membership: staleMembership) == nil)

    let unowned = projection.resolve(
      baseKey: baseKey(
        query: query2, owner: otherSession, list: "list-2", owns: false, renderingID: renderingID),
      localSearch: "", overrides: nil, rows: { rows })
    #expect(unowned.visible.isEmpty)
    #expect(unowned.knownMembers == ListKnownMembers(list: "list-2", owner: otherSession))

    let store = ListKnownMembersStore()
    store.update(known)
    #expect(store.snapshot?.contains(user.id, list: "list-1", owner: owner) == true)
    store.clear(list: "list-1", owner: otherSession)
    #expect(store.snapshot?.contains(user.id, list: "list-1", owner: owner) == false)
  }

  @Test func projectionMemoReusesWorkAcrossRedrawsAndRefreshesOnRowsRevision() {
    let query = QueryIdentity(account: owner.id, timeline: .listMembers, owner: "list-1")
    let initialUsers = (0..<300).map { makeUser($0) }
    var currentRows = makeUserRows(query: query, users: initialUsers)
    let renderingID = UUID()
    var projection = ListPeopleProjection()
    var rowsReads = 0
    var matchCalls = 0

    func resolve(
      localSearch: String, overrides: [UserIdentity: Bool]? = nil, revision: UInt64 = 1
    ) -> ListPeopleProjection.Result {
      projection.resolve(
        baseKey: baseKey(query: query, rowsRevision: revision, renderingID: renderingID),
        localSearch: localSearch, overrides: overrides,
        rows: {
          rowsReads += 1
          return currentRows
        },
        matches: { user, term in
          matchCalls += 1
          return ListPeopleProjection.matches(user, localSearch: term)
        })
    }

    let first = resolve(localSearch: "member 25")
    #expect(!first.visible.isEmpty)
    #expect(rowsReads == 1)
    #expect(matchCalls == 300)

    // 70 repeated body passes and non-removal overrides hit both memo levels.
    for _ in 0..<70 {
      #expect(resolve(localSearch: "member 25") == first)
    }
    #expect(
      resolve(localSearch: "member 25", overrides: [UserIdentity(userID: "user-999"): true])
        == first)
    #expect(rowsReads == 1)
    #expect(matchCalls == 300)

    // New search and removal reuse extracted base users without re-reading model.rows.
    let nextSearch = resolve(localSearch: "member 250")
    #expect(nextSearch.visible.map(\.id) == [UserIdentity(userID: "user-250")])
    #expect(rowsReads == 1)
    #expect(matchCalls == 600)

    let afterRemove = resolve(
      localSearch: "member 250", overrides: [UserIdentity(userID: "user-250"): false])
    #expect(afterRemove.visible.isEmpty)
    #expect(rowsReads == 1)

    // Same user ID with updated name/username refreshes when rowsRevision advances.
    currentRows = makeUserRows(
      query: query, users: [makeUser(250, name: "Alicia", username: "alicia_new")])
    let refreshed = resolve(localSearch: "alicia", revision: 2)
    #expect(refreshed.visible.map(\.name) == ["Alicia"])
    #expect(rowsReads == 2)
  }

  @Test func visibleListsCollectsOncePreservingMembershipMarksAndOwnerScoping() {
    let query = QueryIdentity(
      account: owner.id, timeline: .userLists, owner: "profile-1", child: "ownerships")
    let targetUser = UserIdentity(userID: "profile-1")
    let listA = ListSummary(
      id: "a", name: "Old A", memberCount: 3, ownerID: owner.id.userID, isMember: true)
    let listB = ListSummary(
      id: "b", name: "Deleted B", memberCount: 1, ownerID: owner.id.userID, isMember: false)
    let listC = ListSummary(
      id: "c", name: "List C", memberCount: 2, ownerID: owner.id.userID, isMember: false)
    let rows = [
      TimelineEntryRow(
        id: EntryIdentity(query: query, entryID: "module"),
        pinned: false,
        children: [
          TimelineChildRow(id: "c1", content: .list(listA)),
          TimelineChildRow(id: "c2", content: .label("Header")),
          TimelineChildRow(id: "c3", content: .list(listB)),
        ],
        occurrences: []),
      TimelineEntryRow(
        id: EntryIdentity(query: query, entryID: "single"),
        pinned: false,
        children: [TimelineChildRow(id: "c4", content: .list(listC))],
        occurrences: []),
    ]
    let updatedA = ListSummary(
      id: "a", name: "Renamed A", memberCount: 4, ownerID: owner.id.userID, isMember: nil)

    let visible = ListPeopleProjection.visibleLists(
      rows: rows, owner: owner, managerOwner: owner, deleted: ["b"], summaries: ["a": updatedA])
    #expect(visible.map(\.id) == ["a", "c"])
    #expect(visible.first?.name == "Renamed A")
    #expect(visible.first?.isMember == true)

    // Mismatching manager owner leaves original rows untouched.
    let foreign = ListPeopleProjection.visibleLists(
      rows: rows, owner: otherSession, managerOwner: owner, deleted: ["b"],
      summaries: ["a": updatedA])
    #expect(foreign.map(\.id) == ["a", "b", "c"])
    #expect(foreign.first?.name == "Old A")

    let membership: [String: [UserIdentity: Bool]] = ["a": [targetUser: false]]
    #expect(
      (ListPeopleProjection.overrides(
        for: "a", owner: owner, managerOwner: owner, membership: membership)?[targetUser]
        ?? visible[0].isMember) == false)
    #expect(
      (ListPeopleProjection.overrides(
        for: "a", owner: otherSession, managerOwner: owner, membership: membership)?[targetUser]
        ?? visible[0].isMember) == true)
  }

  @Test func firstCommunityShortCircuitsToFirstMatchingChild() {
    let query = QueryIdentity(account: owner.id, timeline: .community, owner: "comm-1")
    let first = CommunitySummary(id: "comm-1", name: "First Community")
    let second = CommunitySummary(id: "comm-2", name: "Second Community")
    let rows = [
      TimelineEntryRow(
        id: EntryIdentity(query: query, entryID: "e0"),
        pinned: false,
        children: [TimelineChildRow(id: "label", content: .label("Info"))],
        occurrences: []),
      TimelineEntryRow(
        id: EntryIdentity(query: query, entryID: "e1"),
        pinned: false,
        children: [
          TimelineChildRow(id: "gap", content: .gap(.append)),
          TimelineChildRow(id: "c1", content: .community(first)),
          TimelineChildRow(id: "c2", content: .community(second)),
        ],
        occurrences: []),
    ]

    #expect(TimelinePageView.firstCommunity(in: rows) == first)
    #expect(TimelinePageView.firstCommunity(in: [rows[0]]) == nil)
    #expect(TimelinePageView.firstCommunity(in: []) == nil)
  }
}
