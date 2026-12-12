import Foundation
import RoostApplication
import RoostIdentity
import RoostPersistence
import RoostText
import Synchronization
import Testing

@testable import RoostDomain
@testable import RoostUI

@MainActor struct BackgroundShellProjectionTests {
  private let owner = AccountRef(id: AccountID(userID: "shell-owner"), sessionGeneration: 1)
  private let secondAccount = AccountRef(
    id: AccountID(userID: "shell-second"), sessionGeneration: 1)

  private func ownProfileQuery(for account: AccountRef) -> QueryIdentity {
    QueryIdentity(account: account.id, timeline: .user, owner: account.id.userID)
  }

  private func notificationQuery(for account: AccountRef) -> QueryIdentity {
    QueryIdentity(account: account.id, timeline: .notifications, sort: "latest", filter: "")
  }

  private func lease(for account: AccountRef, ticket: TimelineLoadTicket) -> RequestLease {
    RequestLease(
      credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: ticket.generation)
  }

  private func extractOwnUser(from rows: [TimelineEntryRow], account: AccountRef) -> UserRowModel? {
    for row in rows {
      for child in row.children {
        if case .user(let user) = child.content, user.id.userID == account.id.userID {
          return user
        }
      }
    }
    return nil
  }

  private func measure(
    _ projector: TimelineProjector,
    snapshot: TimelineSnapshot,
    filters: FilterRuleSet = .empty
  ) async throws -> (rows: [TimelineEntryRow], counts: [TimelineProjectionWork.Step: Int]) {
    let counts = Mutex<[TimelineProjectionWork.Step: Int]>([:])
    let rows = try await TimelineProjectionWork.$record.withValue(
      { step in counts.withLock { $0[step, default: 0] += 1 } },
      operation: { try await projector.project(snapshot, filters: filters) })
    return (rows, counts.withLock { $0 })
  }

  @Test func ownProfileHeaderMatchesFullUserAndSkipsUnrelatedPostsAndFilters() async throws {
    let query = ownProfileQuery(for: owner)
    let me = UserIdentity(userID: owner.id.userID)
    let avatarA = try #require(URL(string: "https://example.invalid/avatar-a.png"))
    let avatarB = try #require(URL(string: "https://example.invalid/avatar-b.png"))
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)

    let firstTicket = try await store.begin(.refresh, binding: binding)
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    var delta = EntityDelta()
    var myself = UserPatch(id: me, fetchedAt: now)
    myself.name = .value("Personal Reader")
    myself.username = .value("personal")
    myself.avatarURL = .value(avatarA)
    myself.bio = .value("Shell bio")
    myself.followers = .value(42)
    myself.following = .value(18)
    myself.posts = .value(299)
    delta.users = [myself]
    delta.relationships = [
      RelationshipPatch(
        account: owner.id, user: me, fetchedAt: now,
        fields: [.following: .value(false), .muted: .value(false)])
    ]

    var entries: [TimelineEntry] = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "owner-header"), sortIndex: "100001",
        content: .item(.user(me)))
    ]
    for index in 0..<299 {
      let postID = PostIdentity(postID: "profile-post-\(index)")
      var post = PostPatch(id: postID)
      post.author = .value(me)
      post.content = .value(
        .plain(
          TextDocument(
            rawText: "@alpha post \(index) #tag spoiler https://example.invalid/p/\(index)",
            textRevision: "r1", indexUnit: .unicodeScalar)))
      delta.posts.append(post)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "post-\(index)"),
          sortIndex: String(99_000 - index),
          content: .item(.post(.present(postID), repost: nil))))
    }
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(query: query, direction: .refresh, instructions: [.add(entries)]),
        issues: []),
      ticket: firstTicket, lease: lease(for: owner, ticket: firstTicket), now: now)

    let rules = try FilterRuleSet.compile([
      FilterRule(
        id: "warn-spoiler", order: 0,
        expression: FilterExpression(kind: .keyword, source: "spoiler"), fields: .text,
        action: .warn)
    ]).get()

    let initial = try await store.snapshot(binding)
    let fullProjector = TimelineProjector()
    let headerProjector = TimelineProjector(purpose: .ownProfileHeader)

    let full = try await measure(fullProjector, snapshot: initial, filters: rules)
    let header = try await measure(headerProjector, snapshot: initial, filters: rules)

    #expect(full.rows.count == 300)
    #expect(full.counts[.projectedEntry] == 300)
    #expect(full.counts[.indexedEntry] == 300)
    #expect(full.counts[.filterRuleMatch] == 299)

    #expect(header.rows.count == 1)
    #expect(header.counts[.projectedEntry] == 1)
    #expect(header.counts[.indexedEntry, default: 0] == 0)
    #expect(header.counts[.indexedChild, default: 0] == 0)
    #expect(header.counts[.lookup, default: 0] == 0)
    #expect(header.counts[.filterRuleMatch, default: 0] == 0)
    #expect(
      extractOwnUser(from: header.rows, account: owner)
        == extractOwnUser(from: full.rows, account: owner))
    #expect(extractOwnUser(from: header.rows, account: owner)?.avatar == avatarA)

    // Same content revision reuses cached header without re-projecting.
    let repeated = try await measure(headerProjector, snapshot: initial, filters: rules)
    #expect(repeated.rows == header.rows)
    #expect(repeated.counts[.projectedEntry, default: 0] == 0)

    // Unrelated post interaction changes never project posts or run filter rules.
    _ = try await store.confirmPostInteraction(
      .like, value: true, outcome: .applied, post: PostIdentity(postID: "profile-post-10"),
      account: owner)
    let afterPostLike = try await store.snapshot(binding)
    let headerAfterLike = try await measure(
      headerProjector, snapshot: afterPostLike, filters: rules)
    #expect(headerAfterLike.rows == header.rows)
    #expect(headerAfterLike.counts[.projectedEntry] == 1)
    #expect(headerAfterLike.counts[.indexedEntry, default: 0] == 0)
    #expect(headerAfterLike.counts[.filterRuleMatch, default: 0] == 0)

    // Own user profile update refreshes the projected header to match full projection.
    let updateTicket = try await store.begin(.refresh, binding: binding)
    var updateDelta = EntityDelta()
    var updatedMe = UserPatch(id: me, fetchedAt: now.addingTimeInterval(60))
    updatedMe.name = .value("Updated Reader")
    updatedMe.avatarURL = .value(avatarB)
    updatedMe.followers = .value(99)
    updateDelta.users = [updatedMe]
    try await store.commit(
      NormalizedBatch(
        entities: updateDelta,
        patch: TimelinePatch(query: query, direction: .refresh, instructions: [.add(entries)]),
        issues: []),
      ticket: updateTicket, lease: lease(for: owner, ticket: updateTicket),
      now: now.addingTimeInterval(60))

    let updatedSnapshot = try await store.snapshot(binding)
    let updatedFull = try await fullProjector.project(updatedSnapshot, filters: rules)
    let updatedHeader = try await measure(
      headerProjector, snapshot: updatedSnapshot, filters: rules)
    #expect(updatedHeader.counts[.projectedEntry] == 1)
    #expect(updatedHeader.counts[.filterRuleMatch, default: 0] == 0)
    #expect(
      extractOwnUser(from: updatedHeader.rows, account: owner)
        == extractOwnUser(from: updatedFull, account: owner))
    #expect(extractOwnUser(from: updatedHeader.rows, account: owner)?.name == "Updated Reader")
    #expect(extractOwnUser(from: updatedHeader.rows, account: owner)?.avatar == avatarB)

    // Clearing the timeline clears the projected header.
    let clearTicket = try await store.begin(.refresh, binding: binding)
    try await store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(query: query, direction: .refresh, instructions: [.clear]),
        issues: []),
      ticket: clearTicket, lease: lease(for: owner, ticket: clearTicket),
      now: now.addingTimeInterval(120))
    let clearedSnapshot = try await store.snapshot(binding)
    let clearedHeader = try await measure(
      headerProjector, snapshot: clearedSnapshot, filters: rules)
    #expect(clearedHeader.rows.isEmpty)
    #expect(clearedHeader.counts[.projectedEntry, default: 0] == 0)
    #expect(extractOwnUser(from: clearedHeader.rows, account: owner) == nil)
  }

  @Test func ownProfileHeaderHandlesModulesMultipleHeadersMissingUnavailableAndAccountOwnership()
    async throws
  {
    let query = ownProfileQuery(for: owner)
    let me = UserIdentity(userID: owner.id.userID)
    let other = UserIdentity(userID: "other-user")
    let postID = PostIdentity(postID: "unrelated-post")
    let now = Date(timeIntervalSince1970: 1_700_000_500)
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)

    func commit(
      entries: [TimelineEntry],
      users: [UserPatch]
    ) async throws -> TimelineSnapshot {
      let ticket = try await store.begin(.refresh, binding: binding)
      var delta = EntityDelta()
      delta.users = users
      var post = PostPatch(id: postID)
      post.content = .value(
        .plain(
          TextDocument(rawText: "Unrelated post", textRevision: "r1", indexUnit: .unicodeScalar)))
      delta.posts = [post]
      try await store.commit(
        NormalizedBatch(
          entities: delta,
          patch: TimelinePatch(
            query: query, direction: .refresh, instructions: [.clear, .add(entries)]),
          issues: []),
        ticket: ticket, lease: lease(for: owner, ticket: ticket), now: now)
      return try await store.snapshot(binding)
    }

    let fullProjector = TimelineProjector()
    let headerProjector = TimelineProjector(purpose: .ownProfileHeader)

    // 1. Module containing posts, another user, and two own user children keeps only first own child.
    var mePatch = UserPatch(id: me, fetchedAt: now)
    mePatch.name = .value("Module Owner")
    mePatch.username = .value("modowner")
    var otherPatch = UserPatch(id: other, fetchedAt: now)
    otherPatch.name = .value("Other Person")
    let moduleEntry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "profile-module"), sortIndex: "500",
      content: .module([
        TimelineModuleItem(id: "m-post", content: .post(.present(postID), repost: nil)),
        TimelineModuleItem(id: "m-other", content: .user(other)),
        TimelineModuleItem(id: "m-me-first", content: .user(me)),
        TimelineModuleItem(id: "m-me-second", content: .user(me)),
      ]))
    let moduleSnapshot = try await commit(entries: [moduleEntry], users: [mePatch, otherPatch])
    let moduleFull = try await fullProjector.project(moduleSnapshot)
    let moduleHeader = try await measure(headerProjector, snapshot: moduleSnapshot)
    #expect(moduleHeader.rows.count == 1)
    #expect(moduleHeader.rows[0].preservesContext == true)
    #expect(moduleHeader.rows[0].children.map(\.id) == ["m-me-first"])
    #expect(moduleHeader.counts[.projectedEntry] == 1)
    #expect(moduleHeader.counts[.indexedEntry, default: 0] == 0)
    #expect(
      extractOwnUser(from: moduleHeader.rows, account: owner)
        == extractOwnUser(from: moduleFull, account: owner))

    // 2. Multiple headers across entries: skips other users and posts, stops at first own header.
    let multiSnapshot = try await commit(
      entries: [
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "other-header"), sortIndex: "400",
          content: .item(.user(other))),
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "leading-post"), sortIndex: "399",
          content: .item(.post(.present(postID), repost: nil))),
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "first-own"), sortIndex: "398",
          content: .item(.user(me))),
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "second-own"), sortIndex: "397",
          content: .item(.user(me))),
      ],
      users: [mePatch, otherPatch])
    let multiFull = try await fullProjector.project(multiSnapshot)
    let multiHeader = try await measure(headerProjector, snapshot: multiSnapshot)
    #expect(multiHeader.rows.map(\.id.entryID) == ["first-own"])
    #expect(multiHeader.counts[.projectedEntry] == 1)
    #expect(
      extractOwnUser(from: multiHeader.rows, account: owner)
        == extractOwnUser(from: multiFull, account: owner))

    // 3. Follow recommendation entry preceding a real header still yields the real header after
    // ReadingProjection hides follow recommendations, matching full projection.
    let recSnapshot = try await commit(
      entries: [
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "recommended-own"), sortIndex: "350",
          content: .item(.user(me)), purpose: .followRecommendation),
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "real-header"), sortIndex: "349",
          content: .item(.user(me))),
      ],
      users: [mePatch])
    let recFullRaw = try await fullProjector.project(recSnapshot)
    let recHeaderRaw = try await headerProjector.project(recSnapshot)
    let recFullPresentation = try await TimelinePresentation.prepare(
      TimelinePresentationInput(
        snapshot: recSnapshot, rawRows: recFullRaw, previousRows: [], previousLocalRows: [],
        previousState: nil, newPostEntries: [], noticeDismissed: false,
        options: ReadingProjectionOptions(), searchText: ""))
    let recHeaderPresentation = try await TimelinePresentation.prepare(
      TimelinePresentationInput(
        snapshot: recSnapshot, rawRows: recHeaderRaw, previousRows: [], previousLocalRows: [],
        previousState: nil, newPostEntries: [], noticeDismissed: false,
        options: ReadingProjectionOptions(), searchText: ""))
    #expect(recHeaderPresentation.rows.map(\.id.entryID) == ["real-header"])
    #expect(
      extractOwnUser(from: recHeaderPresentation.rows, account: owner)
        == extractOwnUser(from: recFullPresentation.rows, account: owner))

    // 4. Missing own user entry returns empty with zero projected entries.
    let missingEntrySnapshot = try await commit(
      entries: [
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "only-other"), sortIndex: "300",
          content: .item(.user(other))),
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "only-post"), sortIndex: "299",
          content: .item(.post(.present(postID), repost: nil))),
      ],
      users: [otherPatch])
    let missingEntryHeader = try await measure(headerProjector, snapshot: missingEntrySnapshot)
    #expect(missingEntryHeader.rows.isEmpty)
    #expect(missingEntryHeader.counts[.projectedEntry, default: 0] == 0)

    // 5. Missing user record in snapshot.users falls back identically to full projection.
    var missingRecordState = TimelineState(query: query)
    missingRecordState.entries = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "missing-record"), sortIndex: "200",
        content: .item(.user(me)))
    ]
    let missingRecordSnapshot = TimelineSnapshot(
      binding: binding, state: missingRecordState, posts: [:], users: [:])
    let missingRecordFull = try await fullProjector.project(missingRecordSnapshot)
    let missingRecordHeader = try await headerProjector.project(missingRecordSnapshot)
    #expect(missingRecordHeader == missingRecordFull)
    #expect(extractOwnUser(from: missingRecordHeader, account: owner)?.hasIdentityDetails == false)

    // 6. Unavailable own user maps identically to full projection.
    var unavailablePatch = UserPatch(id: me, fetchedAt: now.addingTimeInterval(30))
    unavailablePatch.visibility = .value(.unavailable("suspended"))
    let unavailableSnapshot = try await commit(
      entries: [
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "unavailable-own"), sortIndex: "100",
          content: .item(.user(me)))
      ],
      users: [unavailablePatch])
    let unavailableFull = try await fullProjector.project(unavailableSnapshot)
    let unavailableHeader = try await headerProjector.project(unavailableSnapshot)
    #expect(unavailableHeader == unavailableFull)
    #expect(extractOwnUser(from: unavailableHeader, account: owner)?.available == false)
    #expect(extractOwnUser(from: unavailableHeader, account: owner)?.avatar == nil)

    // 7. Snapshot belonging to a different account query never projects a user header.
    let foreignQuery = ownProfileQuery(for: secondAccount)
    var foreignState = TimelineState(query: foreignQuery)
    foreignState.entries = [
      TimelineEntry(
        id: EntryIdentity(query: foreignQuery, entryID: "foreign-own"), sortIndex: "50",
        content: .item(.user(me)))
    ]
    let foreignSnapshot = TimelineSnapshot(
      binding: binding, state: foreignState, posts: [:], users: unavailableSnapshot.users)
    #expect(try await headerProjector.project(foreignSnapshot).isEmpty)
  }

  @Test func ownProfileModelRestoresEntityOnlyOnFirstFrameAndSurvivesStopReopenAndAccountSwitch()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    await cache.synchronizeAccount(owner)
    await cache.synchronizeAccount(secondAccount)

    // Seed an entity-only cache for `owner` via a cached Home snapshot that carries `owner`'s user.
    let avatarA = try #require(URL(string: "https://example.invalid/entity-only-a.png"))
    let seedStoreA = TimelineStore()
    let homeQueryA = QueryIdentity(account: owner.id, timeline: .home)
    let homeBindingA = try await seedStoreA.bind(
      slotID: UUID(), query: homeQueryA, account: owner)
    let homeTicketA = try await seedStoreA.begin(.refresh, binding: homeBindingA)
    let postA = PostIdentity(postID: "seed-post-a")
    let userA = UserIdentity(userID: owner.id.userID)
    var deltaA = EntityDelta()
    var patchUserA = UserPatch(id: userA, fetchedAt: Date())
    patchUserA.name = .value("Entity Cached A")
    patchUserA.username = .value("entitya")
    patchUserA.avatarURL = .value(avatarA)
    deltaA.users = [patchUserA]
    var patchPostA = PostPatch(id: postA)
    patchPostA.author = .value(userA)
    patchPostA.content = .value(
      .plain(TextDocument(rawText: "Seed home post", textRevision: "r1", indexUnit: .unicodeScalar))
    )
    deltaA.posts = [patchPostA]
    try await seedStoreA.commit(
      NormalizedBatch(
        entities: deltaA,
        patch: TimelinePatch(
          query: homeQueryA, direction: .refresh,
          instructions: [
            .add([
              TimelineEntry(
                id: EntryIdentity(query: homeQueryA, entryID: "home-1"), sortIndex: "100",
                content: .item(.post(.present(postA), repost: nil)))
            ])
          ]),
        issues: []),
      ticket: homeTicketA, lease: lease(for: owner, ticket: homeTicketA))
    let writeTicketA = try await cache.prepareWrite(query: homeQueryA, owner: owner)
    try await cache.write(seedStoreA.archive(homeBindingA), ticket: writeTicketA)

    // Seed a full cached profile page (header + 20 posts) for `secondAccount`.
    let avatarB = try #require(URL(string: "https://example.invalid/profile-b.png"))
    let seedStoreB = TimelineStore()
    let profileQueryB = ownProfileQuery(for: secondAccount)
    let profileBindingB = try await seedStoreB.bind(
      slotID: UUID(), query: profileQueryB, account: secondAccount)
    let profileTicketB = try await seedStoreB.begin(.refresh, binding: profileBindingB)
    let userB = UserIdentity(userID: secondAccount.id.userID)
    var deltaB = EntityDelta()
    var patchUserB = UserPatch(id: userB, fetchedAt: Date())
    patchUserB.name = .value("Account B")
    patchUserB.username = .value("accountb")
    patchUserB.avatarURL = .value(avatarB)
    deltaB.users = [patchUserB]
    var entriesB: [TimelineEntry] = [
      TimelineEntry(
        id: EntryIdentity(query: profileQueryB, entryID: "header-b"), sortIndex: "1000",
        content: .item(.user(userB)))
    ]
    for index in 0..<20 {
      let id = PostIdentity(postID: "b-post-\(index)")
      var post = PostPatch(id: id)
      post.author = .value(userB)
      post.content = .value(
        .plain(
          TextDocument(
            rawText: "Second account post \(index)", textRevision: "r1", indexUnit: .unicodeScalar))
      )
      deltaB.posts.append(post)
      entriesB.append(
        TimelineEntry(
          id: EntryIdentity(query: profileQueryB, entryID: "b-entry-\(index)"),
          sortIndex: String(900 - index),
          content: .item(.post(.present(id), repost: nil))))
    }
    try await seedStoreB.commit(
      NormalizedBatch(
        entities: deltaB,
        patch: TimelinePatch(
          query: profileQueryB, direction: .refresh, instructions: [.add(entriesB)]),
        issues: []),
      ticket: profileTicketB, lease: lease(for: secondAccount, ticket: profileTicketB))
    let writeTicketB = try await cache.prepareWrite(query: profileQueryB, owner: secondAccount)
    try await cache.write(seedStoreB.archive(profileBindingB), ticket: writeTicketB)

    // Cold open `ownProfile` for `owner`: first ready frame already has `.entityOnly` header + avatar.
    let liveStore = TimelineStore()
    let reader = TimelineReader(
      store: liveStore, cache: cache, source: UnconfiguredTimelineDataSource())
    let model = TimelinePageModel(
      refreshGate: TimelineRefreshGate(minimumAge: .greatestFiniteMagnitude),
      projectionPurpose: .ownProfileHeader)
    let profileQueryA = ownProfileQuery(for: owner)

    model.start(query: profileQueryA, account: owner, reader: reader, refresh: false)
    await expectObservation { model.phase == .ready }
    #expect(model.cacheState == .entityOnly)
    #expect(model.owns(query: profileQueryA, account: owner))
    #expect(model.rows.count == 1)
    #expect(extractOwnUser(from: model.rows, account: owner)?.name == "Entity Cached A")
    #expect(extractOwnUser(from: model.rows, account: owner)?.avatar == avatarA)

    let firstProjector = try #require(model.ownedProjector)
    #expect(await firstProjector.purpose == .ownProfileHeader)

    // Stopping clears rows, state, and ownedProjector; switching to secondAccount creates a fresh
    // `.ownProfileHeader` projector and keeps only the new account's single header row.
    await model.stop()?.value
    #expect(model.ownedProjector == nil)
    #expect(model.rows.isEmpty)
    #expect(model.state == nil)
    #expect(model.phase == .idle)

    model.start(query: profileQueryB, account: secondAccount, reader: reader, refresh: false)
    await expectObservation { model.phase == .ready }
    let secondProjector = try #require(model.ownedProjector)
    #expect(secondProjector !== firstProjector)
    #expect(await secondProjector.purpose == .ownProfileHeader)
    #expect(model.owns(query: profileQueryB, account: secondAccount))
    #expect(!model.owns(query: profileQueryA, account: owner))
    #expect(model.state?.entries.count == 21)
    #expect(model.rows.count == 1)
    #expect(extractOwnUser(from: model.rows, account: secondAccount)?.name == "Account B")
    #expect(extractOwnUser(from: model.rows, account: secondAccount)?.avatar == avatarB)

    await model.stop()?.value
    await cache.close()
  }

  @Test func notificationBadgeStateOnlyProjectsNoRowsWhilePreservingStateUnreadAndOrdering()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    await cache.synchronizeAccount(owner)
    await cache.synchronizeAccount(secondAccount)

    let query = notificationQuery(for: owner)
    let newestDate = Date()
    let liveDate = newestDate.addingTimeInterval(-300)
    let olderDate = newestDate.addingTimeInterval(-600)

    let seedStore = TimelineStore()
    let seedBinding = try await seedStore.bind(slotID: UUID(), query: query, account: owner)
    let seedTicket = try await seedStore.begin(.refresh, binding: seedBinding)
    var delta = EntityDelta()
    var entries: [TimelineEntry] = []
    for index in 0..<300 {
      let postID = PostIdentity(postID: "notif-post-\(index)")
      var post = PostPatch(id: postID)
      post.content = .value(
        .plain(
          TextDocument(
            rawText: "Notification target \(index) spoiler", textRevision: "r1",
            indexUnit: .unicodeScalar)))
      delta.posts.append(post)
      let content: TimelineItemContent =
        index.isMultiple(of: 3)
        ? .post(.present(postID), repost: nil)
        : .notification(
          TimelineNotification(
            id: "notif-\(index)", icon: "heart_icon",
            message: TextDocument(
              rawText: "Someone liked post \(index)", textRevision: "n1", indexUnit: .utf16),
            targets: [.present(postID)], actors: [UserIdentity(userID: "actor-\(index)")]))
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "n-\(index)"),
          sortIndex: String(99_000 - index), content: .item(content)))
    }
    try await seedStore.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: query, direction: .refresh,
          instructions: [.add(entries), .markUnreadGreaterThan("98998")]),
        issues: []),
      ticket: seedTicket, lease: lease(for: owner, ticket: seedTicket), now: olderDate)

    let seedSnapshot = try await seedStore.snapshot(seedBinding)
    let rules = try FilterRuleSet.compile([
      FilterRule(
        id: "hide-spoiler", order: 0,
        expression: FilterExpression(kind: .keyword, source: "spoiler"), fields: .text,
        action: .hide)
    ]).get()

    let full = try await measure(TimelineProjector(), snapshot: seedSnapshot, filters: rules)
    let stateOnly = try await measure(
      TimelineProjector(purpose: .stateOnly), snapshot: seedSnapshot, filters: rules)
    #expect(full.counts[.projectedEntry] == 300)
    #expect(full.counts[.indexedEntry] == 300)
    #expect(stateOnly.rows.isEmpty)
    #expect(stateOnly.counts[.projectedEntry, default: 0] == 0)
    #expect(stateOnly.counts[.indexedEntry, default: 0] == 0)
    #expect(stateOnly.counts[.indexedChild, default: 0] == 0)
    #expect(stateOnly.counts[.lookup, default: 0] == 0)
    #expect(stateOnly.counts[.filterRuleMatch, default: 0] == 0)

    let writeTicket = try await cache.prepareWrite(query: query, owner: owner)
    try await cache.write(seedStore.archive(seedBinding), ticket: writeTicket)

    let liveStore = TimelineStore()
    let reader = TimelineReader(
      store: liveStore, cache: cache, source: UnconfiguredTimelineDataSource())
    let badge = TimelinePageModel(
      refreshGate: TimelineRefreshGate(minimumAge: .greatestFiniteMagnitude),
      projectionPurpose: .stateOnly)

    badge.start(
      query: query, account: owner, reader: reader, refresh: false, exposureActive: false,
      sceneActive: false)
    await expectObservation { badge.phase == .ready && badge.state != nil }

    let firstProjector = try #require(badge.ownedProjector)
    #expect(await firstProjector.purpose == .stateOnly)
    #expect(badge.rows.isEmpty)
    #expect(badge.state?.entries.count == 300)
    #expect(badge.state?.fetchedAt == olderDate)
    #expect(badge.state?.unreadEntries["n-0"] == true)
    #expect(badge.state?.unreadEntries["n-1"] == true)
    #expect(badge.state?.unreadEntries["n-2"] == false)

    // NotificationAttention respects newer live read over an older passive cache snapshot.
    let attention = NotificationAttention(owner: owner)
    var liveState = TimelineState(query: query)
    liveState.fetchedAt = liveDate
    liveState.unreadEntries = ["live-only": true]
    attention.update(liveState, owner: owner)
    #expect(attention.unread == ["live-only"])
    attention.update(badge.state, owner: owner)
    #expect(attention.unread == ["live-only"])

    // A newer commit advances revision, fetchedAt, and unreadEntries while keeping rows empty.
    let badgeBinding = try #require(badge.binding)
    let previousRevision = try #require(badge.state?.revision)
    let nextTicket = try await liveStore.begin(.refresh, binding: badgeBinding)
    let freshEntry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "fresh-notif"), sortIndex: "100000",
      content: .item(
        .notification(
          TimelineNotification(
            id: "fresh-notif", icon: "heart_icon",
            message: TextDocument(rawText: "Fresh", textRevision: "n2", indexUnit: .utf16),
            targets: []))))
    try await liveStore.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: query, direction: .refresh,
          instructions: [.clear, .add([freshEntry]), .markUnreadGreaterThan("99999")]),
        issues: []),
      ticket: nextTicket, lease: lease(for: owner, ticket: nextTicket), now: newestDate)

    await expectObservation { badge.state?.fetchedAt == newestDate }
    #expect(badge.rows.isEmpty)
    #expect((badge.state?.revision ?? 0) > previousRevision)
    #expect(badge.state?.unreadEntries == ["fresh-notif": true])
    attention.update(badge.state, owner: owner)
    #expect(attention.unread == ["fresh-notif"])

    // Stop and restart for a different account creates a fresh `.stateOnly` projector and isolates state.
    await badge.stop()?.value
    #expect(badge.ownedProjector == nil)
    #expect(badge.state == nil)

    let secondQuery = notificationQuery(for: secondAccount)
    badge.start(
      query: secondQuery, account: secondAccount, reader: reader, refresh: false,
      exposureActive: false, sceneActive: false)
    await expectObservation { badge.phase == .ready }
    let secondProjector = try #require(badge.ownedProjector)
    #expect(secondProjector !== firstProjector)
    #expect(await secondProjector.purpose == .stateOnly)
    #expect(badge.owns(query: secondQuery, account: secondAccount))
    #expect(!badge.owns(query: query, account: owner))
    #expect(badge.rows.isEmpty)

    await badge.stop()?.value
    await cache.close()
  }

  @Test func defaultTimelinePageModelRetainsFullProjection() async throws {
    let model = TimelinePageModel()
    let query = ownProfileQuery(for: owner)
    let me = UserIdentity(userID: owner.id.userID)
    let postID = PostIdentity(postID: "visible-profile-post")
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    var delta = EntityDelta()
    var myself = UserPatch(id: me, fetchedAt: Date())
    myself.name = .value("Visible Profile")
    delta.users = [myself]
    var post = PostPatch(id: postID)
    post.author = .value(me)
    post.content = .value(
      .plain(TextDocument(rawText: "Visible post", textRevision: "r1", indexUnit: .unicodeScalar)))
    delta.posts = [post]
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: query, direction: .refresh,
          instructions: [
            .add([
              TimelineEntry(
                id: EntryIdentity(query: query, entryID: "header"), sortIndex: "2",
                content: .item(.user(me))),
              TimelineEntry(
                id: EntryIdentity(query: query, entryID: "post"), sortIndex: "1",
                content: .item(.post(.present(postID), repost: nil))),
            ])
          ]),
        issues: []),
      ticket: ticket, lease: lease(for: owner, ticket: ticket))

    let snapshot = try await store.snapshot(binding)
    let rows = try await model.projector.project(snapshot, filters: .empty)
    #expect(await model.ownedProjector?.purpose == .full)
    #expect(model.snapshotScope == .full)
    #expect(rows.count == 2)
  }

  private func seedProfileArchive(
    in cache: TimelineFileCache,
    account: AccountRef,
    prefix: String,
    name: String,
    avatar: URL,
    postCount: Int
  ) async throws {
    let query = ownProfileQuery(for: account)
    let me = UserIdentity(provider: account.id.provider, userID: account.id.userID)
    let seedStore = TimelineStore()
    let binding = try await seedStore.bind(slotID: UUID(), query: query, account: account)
    let ticket = try await seedStore.begin(.refresh, binding: binding)
    let now = Date(timeIntervalSince1970: 1_700_001_000)

    var delta = EntityDelta()
    var ownPatch = UserPatch(id: me, fetchedAt: now)
    ownPatch.name = .value(name)
    ownPatch.username = .value(prefix)
    ownPatch.avatarURL = .value(avatar)
    ownPatch.followers = .value(42)
    delta.users.append(ownPatch)
    delta.relationships.append(
      RelationshipPatch(
        account: account.id, user: me, fetchedAt: now, fields: [.following: .value(false)]))

    var entries: [TimelineEntry] = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "\(prefix)-header"), sortIndex: "999999",
        content: .item(.user(me)))
    ]
    entries.reserveCapacity(postCount + 1)
    for index in 0..<postCount {
      let postID = PostIdentity(provider: account.id.provider, postID: "\(prefix)-post-\(index)")
      let otherAuthor = UserIdentity(
        provider: account.id.provider, userID: "\(prefix)-author-\(index)")
      var post = PostPatch(id: postID)
      post.author = .value(otherAuthor)
      post.content = .value(
        .plain(
          TextDocument(
            rawText: "\(prefix) post body \(index)", textRevision: "r1", indexUnit: .unicodeScalar))
      )
      delta.posts.append(post)
      var authorPatch = UserPatch(id: otherAuthor, fetchedAt: now)
      authorPatch.name = .value("Author \(index)")
      authorPatch.username = .value("author\(index)")
      delta.users.append(authorPatch)
      delta.relationships.append(
        RelationshipPatch(
          account: account.id, user: otherAuthor, fetchedAt: now,
          fields: [.following: .value(index.isMultiple(of: 2))]))
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "\(prefix)-entry-\(index)"),
          sortIndex: String(900_000 - index),
          content: .item(.post(.present(postID), repost: nil))))
    }
    try await seedStore.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(query: query, direction: .refresh, instructions: [.add(entries)]),
        issues: []),
      ticket: ticket, lease: lease(for: account, ticket: ticket), now: now)
    let writeTicket = try await cache.prepareWrite(query: query, owner: account)
    try await cache.write(seedStore.archive(binding), ticket: writeTicket)
  }

  private func seedNotificationArchive(
    in cache: TimelineFileCache,
    account: AccountRef,
    prefix: String,
    count: Int,
    now: Date
  ) async throws {
    let query = notificationQuery(for: account)
    let seedStore = TimelineStore()
    let binding = try await seedStore.bind(slotID: UUID(), query: query, account: account)
    let ticket = try await seedStore.begin(.refresh, binding: binding)

    var delta = EntityDelta()
    var entries: [TimelineEntry] = []
    entries.reserveCapacity(count)
    for index in 0..<count {
      let postID = PostIdentity(provider: account.id.provider, postID: "\(prefix)-npost-\(index)")
      let actor = UserIdentity(provider: account.id.provider, userID: "\(prefix)-actor-\(index)")
      var post = PostPatch(id: postID)
      post.author = .value(actor)
      post.content = .value(
        .plain(
          TextDocument(
            rawText: "\(prefix) target \(index)", textRevision: "r1", indexUnit: .unicodeScalar)))
      delta.posts.append(post)
      var actorPatch = UserPatch(id: actor, fetchedAt: now)
      actorPatch.name = .value("Actor \(index)")
      delta.users.append(actorPatch)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "\(prefix)-n-\(index)"),
          sortIndex: String(99_000 - index),
          content: .item(
            .notification(
              TimelineNotification(
                id: "\(prefix)-notif-\(index)", icon: "heart_icon",
                message: TextDocument(
                  rawText: "Liked \(index)", textRevision: "n1", indexUnit: .utf16),
                targets: [.present(postID)], actors: [actor])))))
    }
    try await seedStore.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: query, direction: .refresh,
          instructions: [.add(entries), .markUnreadGreaterThan("98998")]),
        issues: []),
      ticket: ticket, lease: lease(for: account, ticket: ticket), now: now)
    let writeTicket = try await cache.prepareWrite(query: query, owner: account)
    try await cache.write(seedStore.archive(binding), ticket: writeTicket)
  }

  @Test
  func backgroundShellModelsAvoidFullStoreSnapshotsAcross300PostsUpdatesClearAndAccountSwitch()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    await cache.synchronizeAccount(owner)
    await cache.synchronizeAccount(secondAccount)

    let avatarA = try #require(URL(string: "https://example.invalid/shell-a.png"))
    let avatarB = try #require(URL(string: "https://example.invalid/shell-b.png"))
    let cachedDate = Date().addingTimeInterval(-600)
    try await seedProfileArchive(
      in: cache, account: owner, prefix: "owner", name: "Owner A", avatar: avatarA, postCount: 300)
    try await seedNotificationArchive(
      in: cache, account: owner, prefix: "owner", count: 300, now: cachedDate)
    try await seedProfileArchive(
      in: cache, account: secondAccount, prefix: "second", name: "Owner B", avatar: avatarB,
      postCount: 300)
    try await seedNotificationArchive(
      in: cache, account: secondAccount, prefix: "second", count: 300, now: cachedDate)

    let liveStore = TimelineStore()
    let reader = TimelineReader(
      store: liveStore, cache: cache, source: UnconfiguredTimelineDataSource())
    let ownProfile = TimelinePageModel(
      refreshGate: TimelineRefreshGate(minimumAge: .greatestFiniteMagnitude),
      projectionPurpose: .ownProfileHeader)
    let badge = TimelinePageModel(
      refreshGate: TimelineRefreshGate(minimumAge: .greatestFiniteMagnitude),
      projectionPurpose: .stateOnly)
    #expect(ownProfile.snapshotScope == .ownProfileHeader)
    #expect(badge.snapshotScope == .stateOnly)

    let ownerProfileQuery = ownProfileQuery(for: owner)
    let ownerNotificationQuery = notificationQuery(for: owner)
    ownProfile.start(query: ownerProfileQuery, account: owner, reader: reader, refresh: false)
    badge.start(
      query: ownerNotificationQuery, account: owner, reader: reader, refresh: false,
      exposureActive: false, sceneActive: false)

    await expectObservation { ownProfile.phase == .ready && ownProfile.rows.count == 1 }
    await expectObservation { badge.phase == .ready && badge.state?.entries.count == 300 }

    #expect(await liveStore.snapshotProjectionBuildCount == 0)
    #expect(await liveStore.cachedProjectionCount == 0)
    #expect(ownProfile.lastSnapshot?.posts.isEmpty == true)
    #expect(ownProfile.lastSnapshot?.users.count == 1)
    #expect(ownProfile.lastSnapshot?.relationships.count == 1)
    #expect(extractOwnUser(from: ownProfile.rows, account: owner)?.name == "Owner A")
    #expect(extractOwnUser(from: ownProfile.rows, account: owner)?.avatar == avatarA)
    #expect(extractOwnUser(from: ownProfile.rows, account: owner)?.followed == false)

    #expect(badge.rows.isEmpty)
    #expect(badge.lastSnapshot?.posts.isEmpty == true)
    #expect(badge.lastSnapshot?.users.isEmpty == true)
    #expect(badge.lastSnapshot?.relationships.isEmpty == true)
    #expect(badge.state?.unreadEntries["owner-n-0"] == true)
    #expect(badge.state?.unreadEntries["owner-n-2"] == false)

    // Narrow post interaction, own user update, and relationship update never trigger full builds.
    let ownerUser = UserIdentity(provider: owner.id.provider, userID: owner.id.userID)
    _ = try await liveStore.confirmPostInteraction(
      .like, value: true, outcome: .applied,
      post: PostIdentity(provider: owner.id.provider, postID: "owner-post-5"), account: owner)
    var updatedOwner = UserPatch(id: ownerUser, fetchedAt: Date())
    updatedOwner.name = .value("Owner A Updated")
    _ = try await liveStore.applyOwnProfile(updatedOwner, account: owner)
    _ = try await liveStore.applyRelationship(.muted, value: true, user: ownerUser, account: owner)

    await expectObservation {
      extractOwnUser(from: ownProfile.rows, account: owner)?.name == "Owner A Updated"
        && extractOwnUser(from: ownProfile.rows, account: owner)?.muted == true
    }
    #expect(await liveStore.snapshotProjectionBuildCount == 0)
    #expect(await liveStore.cachedProjectionCount == 0)
    #expect(ownProfile.lastSnapshot?.posts.isEmpty == true)

    // Notification update refreshes state/unreadEntries without building entities or rows.
    let badgeBinding = try #require(badge.binding)
    let notifTicket = try await liveStore.begin(.refresh, binding: badgeBinding)
    let freshNotif = TimelineEntry(
      id: EntryIdentity(query: ownerNotificationQuery, entryID: "fresh-owner-notif"),
      sortIndex: "100000",
      content: .item(
        .notification(
          TimelineNotification(
            id: "fresh-owner-notif", icon: "heart_icon",
            message: TextDocument(rawText: "Fresh", textRevision: "n2", indexUnit: .utf16),
            targets: []))))
    try await liveStore.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: ownerNotificationQuery, direction: .refresh,
          instructions: [.clear, .add([freshNotif]), .markUnreadGreaterThan("99999")]),
        issues: []),
      ticket: notifTicket, lease: lease(for: owner, ticket: notifTicket), now: Date())
    await expectObservation { badge.state?.unreadEntries == ["fresh-owner-notif": true] }
    #expect(badge.rows.isEmpty)
    #expect(await liveStore.snapshotProjectionBuildCount == 0)
    #expect(await liveStore.cachedProjectionCount == 0)

    // Clearing ownProfile removes the header row and clears snapshot.users.
    let profileBinding = try #require(ownProfile.binding)
    let clearTicket = try await liveStore.begin(.refresh, binding: profileBinding)
    try await liveStore.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: ownerProfileQuery, direction: .refresh, instructions: [.clear]),
        issues: []),
      ticket: clearTicket, lease: lease(for: owner, ticket: clearTicket), now: Date())
    await expectObservation { ownProfile.rows.isEmpty }
    #expect(ownProfile.lastSnapshot?.users.isEmpty == true)
    #expect(ownProfile.lastSnapshot?.relationships.isEmpty == true)
    #expect(await liveStore.snapshotProjectionBuildCount == 0)
    #expect(await liveStore.cachedProjectionCount == 0)

    // Cross-account switch keeps zero full snapshot builds and isolates both models.
    await ownProfile.stop()?.value
    await badge.stop()?.value

    let secondProfileQuery = ownProfileQuery(for: secondAccount)
    let secondNotificationQuery = notificationQuery(for: secondAccount)
    ownProfile.start(
      query: secondProfileQuery, account: secondAccount, reader: reader, refresh: false)
    badge.start(
      query: secondNotificationQuery, account: secondAccount, reader: reader, refresh: false,
      exposureActive: false, sceneActive: false)

    await expectObservation {
      ownProfile.phase == .ready
        && extractOwnUser(from: ownProfile.rows, account: secondAccount)?.name == "Owner B"
    }
    await expectObservation {
      badge.phase == .ready
        && badge.state?.query == secondNotificationQuery
        && badge.state?.entries.count == 300
    }
    #expect(await liveStore.snapshotProjectionBuildCount == 0)
    #expect(await liveStore.cachedProjectionCount == 0)
    #expect(ownProfile.owns(query: secondProfileQuery, account: secondAccount))
    #expect(!ownProfile.owns(query: ownerProfileQuery, account: owner))
    #expect(extractOwnUser(from: ownProfile.rows, account: secondAccount)?.avatar == avatarB)
    #expect(ownProfile.lastSnapshot?.posts.isEmpty == true)
    #expect(ownProfile.lastSnapshot?.users.count == 1)
    #expect(badge.owns(query: secondNotificationQuery, account: secondAccount))
    #expect(badge.rows.isEmpty)
    #expect(badge.lastSnapshot?.posts.isEmpty == true)

    await ownProfile.stop()?.value
    await badge.stop()?.value
    #expect(await liveStore.bindingCount == 0)
    #expect(await liveStore.snapshotProjectionBuildCount == 0)
    #expect(await liveStore.cachedProjectionCount == 0)
    await cache.close()
  }

  @Test func defaultAndInjectedProjectorModelsKeepFullSnapshotScope() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    await cache.synchronizeAccount(owner)

    let avatar = try #require(URL(string: "https://example.invalid/full-scope.png"))
    try await seedProfileArchive(
      in: cache, account: owner, prefix: "full", name: "Full Owner", avatar: avatar, postCount: 5)

    let liveStore = TimelineStore()
    let reader = TimelineReader(
      store: liveStore, cache: cache, source: UnconfiguredTimelineDataSource())
    let query = ownProfileQuery(for: owner)

    let defaultModel = TimelinePageModel()
    #expect(defaultModel.snapshotScope == .full)
    defaultModel.start(query: query, account: owner, reader: reader, refresh: false)
    await expectObservation { defaultModel.phase == .ready && defaultModel.rows.count == 6 }
    #expect(await liveStore.snapshotProjectionBuildCount == 1)
    #expect(await liveStore.cachedProjectionCount == 1)
    #expect(defaultModel.lastSnapshot?.posts.count == 5)
    #expect(defaultModel.lastSnapshot?.users.count == 6)
    #expect(defaultModel.lastSnapshot?.relationships.count == 6)

    await defaultModel.stop()?.value
    #expect(await liveStore.cachedProjectionCount == 0)

    let recorder = RecordingSnapshotProjector()
    let injectedModel = TimelinePageModel(projector: recorder)
    #expect(injectedModel.snapshotScope == .full)
    injectedModel.start(query: query, account: owner, reader: reader, refresh: false)
    await expectObservation { injectedModel.phase == .ready && injectedModel.rows.count == 6 }
    #expect(await liveStore.snapshotProjectionBuildCount == 2)
    #expect(await liveStore.cachedProjectionCount == 1)
    #expect(
      await recorder.receivedSnapshots.first
        == RecordingSnapshotProjector.Counts(posts: 5, users: 6, relationships: 6))

    await injectedModel.stop()?.value
    #expect(await liveStore.cachedProjectionCount == 0)
    #expect(await liveStore.bindingCount == 0)
    await cache.close()
  }
}

private actor RecordingSnapshotProjector: TimelineProjecting {
  struct Counts: Equatable, Sendable {
    let posts: Int
    let users: Int
    let relationships: Int
  }

  private let base = TimelineProjector()
  private(set) var receivedSnapshots: [Counts] = []

  func project(_ snapshot: TimelineSnapshot, filters: FilterRuleSet) async throws
    -> [TimelineEntryRow]
  {
    receivedSnapshots.append(
      Counts(
        posts: snapshot.posts.count, users: snapshot.users.count,
        relationships: snapshot.relationships.count))
    return try await base.project(snapshot, filters: filters)
  }
}
