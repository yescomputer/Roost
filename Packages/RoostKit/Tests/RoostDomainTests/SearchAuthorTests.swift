import Foundation
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostDomain

/// A search from a profile: the author scope's query and the result types it is read through.
struct SearchAuthorTests {
  private let account = AccountRef(id: AccountID(userID: "fixture-reader"), sessionGeneration: 1)
  private func author(_ username: String, name: String = "Same Name") -> SearchAuthor {
    SearchAuthor(username: username, name: name, avatar: nil)!
  }

  @Test func usernameIsCheckedBeforeAProfileOffersTheSearch() throws {
    #expect(author("River_Photo").username == "River_Photo")
    let written = SearchAuthor(username: "@river_photo", name: "", avatar: nil)
    #expect(written?.username == "river_photo")
    for invalid in [nil, "", "@", "river photo", "river-photo", "sixteen_letters_", "河流", "a\n"] {
      #expect(SearchAuthor(username: invalid, name: "Name", avatar: nil) == nil)
    }
    let route = AppRoute.authorSearch(author("river_photo"))
    let decoded = try JSONDecoder().decode(AppRoute.self, from: JSONEncoder().encode(route))
    #expect(decoded == route)
    let forged = Data(
      #"{"authorSearch":{"_0":{"username":"not valid","name":"Name"}}}"#.utf8)
    #expect(throws: DecodingError.self) { try JSONDecoder().decode(AppRoute.self, from: forged) }
  }

  @Test func keywordsAreAddedAfterTheAuthorAndOnlyTheUsernameChangesTheQuery() {
    let river = author("river_photo")
    #expect(river.query(keywords: "") == "from:river_photo")
    #expect(river.query(keywords: "   ") == "from:river_photo")
    #expect(river.query(keywords: "杭州") == "from:river_photo 杭州")
    #expect(river.query(keywords: " 杭州  夜景 ") == "from:river_photo 杭州  夜景")
    // Two accounts sharing a name are two searches; the name and picture never reach X.
    let namesake = SearchAuthor(
      username: "river_photo2", name: "Same Name",
      avatar: URL(string: "https://pbs.twimg.com/profile_images/1/a.jpg"))!
    #expect(namesake.query(keywords: "杭州") == "from:river_photo2 杭州")
    #expect(namesake.query(keywords: "杭州") != river.query(keywords: "杭州"))
  }

  @Test func authorTheKeywordsAlreadyNameIsNotAddedAgain() {
    let river = author("River_Photo")
    // The same account as a plain word, in any case, with or without the @.
    #expect(river.query(keywords: "from:river_photo 杭州") == "from:river_photo 杭州")
    #expect(river.query(keywords: "杭州 FROM:@RIVER_PHOTO") == "杭州 FROM:@RIVER_PHOTO")
    // Another account is the person's own condition: sent as written, the scope still added.
    #expect(river.query(keywords: "from:lake 杭州") == "from:River_Photo from:lake 杭州")
    #expect(river.query(keywords: "from:@lake") == "from:River_Photo from:@lake")
    // Inside quotes it is text to find, not a condition.
    #expect(
      river.query(keywords: #""from:river_photo" 杭州"#)
        == #"from:River_Photo "from:river_photo" 杭州"#)
    #expect(
      river.query(keywords: #""say \"from:river_photo\"""#)
        == #"from:River_Photo "say \"from:river_photo\"""#)
    // A negated or grouped one changes what the person asked for, so the scope stays.
    #expect(river.query(keywords: "-from:river_photo") == "from:River_Photo -from:river_photo")
    #expect(
      river.query(keywords: "(from:river_photo 杭州)") == "from:River_Photo (from:river_photo 杭州)")
    // A username that only starts the same is another account.
    #expect(river.query(keywords: "from:river_photos") == "from:River_Photo from:river_photos")
    // A bare @ is a mention, not the author.
    #expect(river.query(keywords: "@river_photo") == "from:River_Photo @river_photo")
  }

  @Test func alternativesStayInsideTheAuthorScope() {
    let river = author("river_photo")
    #expect(river.query(keywords: "杭州 OR 宁波") == "from:river_photo (杭州 OR 宁波)")
    // Even when one branch names the author, the other must not widen the search.
    #expect(
      river.query(keywords: "from:river_photo OR from:lake")
        == "from:river_photo (from:river_photo OR from:lake)")
    // A lowercase "or" is a word, and an OR inside quotes is text.
    #expect(river.query(keywords: "杭州 or 宁波") == "from:river_photo 杭州 or 宁波")
    #expect(river.query(keywords: #""杭州 OR 宁波""#) == #"from:river_photo "杭州 OR 宁波""#)
    // Unbalanced text is sent as written rather than wrapped into something else.
    #expect(river.query(keywords: "(杭州 OR 宁波") == "from:river_photo (杭州 OR 宁波")
  }

  @Test func photoAndVideoSearchesKeepTheirOwnMediaFilterAroundTheAuthor() throws {
    let raw = author("river_photo").query(keywords: "杭州 OR 宁波")
    let photos = QueryIdentity(account: account.id, timeline: .search, child: "image", filter: raw)
    let videos = QueryIdentity(account: account.id, timeline: .search, child: "video", filter: raw)
    guard case .search(_, let filter, let child?) = TimelineQuery(photos) else {
      Issue.record("photos is not a search")
      return
    }
    #expect(filter == raw)
    #expect(child.rawQuery(for: filter) == "(from:river_photo (杭州 OR 宁波)) filter:images")
    #expect(child.product == "Media")
    guard case .search(_, _, let videoChild?) = TimelineQuery(videos) else {
      Issue.record("videos is not a search")
      return
    }
    #expect(videoChild.rawQuery(for: raw) == "(from:river_photo (杭州 OR 宁波)) filter:videos")
    #expect(videoChild.product == "Media")
    #expect(photos != videos)
  }

  // MARK: Pages of one search stay apart

  private func search(_ raw: String, child: String? = nil, account: AccountRef? = nil)
    -> QueryIdentity
  {
    QueryIdentity(
      account: (account ?? self.account).id, timeline: .search, child: child, filter: raw)
  }
  private func entry(_ id: String, _ query: QueryIdentity) -> TimelineEntry {
    TimelineEntry(
      id: EntryIdentity(query: query, entryID: id), sortIndex: id,
      content: .item(.post(.present(PostIdentity(postID: id)), repost: nil)))
  }
  private func commit(
    _ store: TimelineStore, _ ticket: TimelineLoadTicket, _ ids: [String], bottom: String? = nil
  ) async throws {
    let query = ticket.binding.query
    try await store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: query, direction: ticket.direction,
          instructions: [.add(ids.map { entry($0, query) })],
          cursors: bottom.map { [.bottom: .value(TimelineCursor(token: $0))] } ?? [:]),
        issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(
          account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
  }

  @Test func aLatePageForOldKeywordsNeverReachesTheNewSearch() async throws {
    let store = TimelineStore()
    let river = author("river_photo")
    let slot = UUID()
    let hangzhou = search(river.query(keywords: "杭州"))
    let first = try await store.bind(slotID: slot, query: hangzhou, account: account)
    try await commit(store, try await store.begin(.refresh, binding: first), ["h1"], bottom: "h")
    let lateAppend = try await store.begin(.append, binding: first)
    // The person changes the keywords; the same slot now reads the new search.
    let ningbo = search(river.query(keywords: "宁波"))
    let second = try await store.bind(slotID: slot, query: ningbo, account: account)
    await #expect(throws: OwnershipError.self) {
      try await commit(store, lateAppend, ["h4"], bottom: "h-next")
    }
    let fresh = try await store.snapshot(second)
    #expect(fresh.state.entries.isEmpty && fresh.state.cursors.isEmpty)
    // A page of the new search starts from its own first page.
    try await commit(store, try await store.begin(.refresh, binding: second), ["n1"], bottom: "n")
    #expect(try await store.snapshot(second).state.entries.map(\.id.entryID) == ["n1"])
    // A page answering the old query is refused even on a ticket of the new one.
    let ticket = try await store.begin(.append, binding: second)
    await #expect(throws: TimelineError.self) {
      try await store.commit(
        NormalizedBatch(
          entities: EntityDelta(),
          patch: TimelinePatch(
            query: hangzhou, direction: .append, instructions: [.add([entry("h5", hangzhou)])]),
          issues: []),
        ticket: ticket,
        lease: RequestLease(
          credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
          queryGeneration: ticket.generation))
    }
    #expect(try await store.snapshot(second).state.entries.map(\.id.entryID) == ["n1"])
  }

  @Test func removingTheAuthorOrChangingItIsAnotherSearch() {
    let keywords = "杭州"
    let scoped = search(author("river_photo").query(keywords: keywords))
    let other = search(author("lake").query(keywords: keywords))
    let wide = search(keywords)
    #expect(Set([scoped, other, wide]).count == 3)
  }

  @Test func eachResultTypeKeepsItsOwnPagesCursorsAndFailures() async throws {
    let store = TimelineStore()
    let raw = author("river_photo").query(keywords: "杭州")
    let top = try await store.bind(slotID: UUID(), query: search(raw), account: account)
    let topLoad = try await store.begin(.refresh, binding: top)
    try await commit(store, topLoad, ["t1", "t2"], bottom: "t")
    try await commit(store, try await store.begin(.append, binding: top), ["t3"], bottom: "t2")
    // Switching to Latest starts from Latest's first page, not from Top's cursor.
    let latest = try await store.bind(
      slotID: UUID(), query: search(raw, child: "live"), account: account)
    let latestLoad = try await store.begin(.refresh, binding: latest)
    #expect(latestLoad.cursor == nil)
    await store.fail(latestLoad, reason: .transport)
    #expect(try await store.snapshot(latest).state.loads[.refresh] == .failed(.transport))
    let photos = try await store.bind(
      slotID: UUID(), query: search(raw, child: "image"), account: account)
    try await commit(store, try await store.begin(.refresh, binding: photos), ["p1"], bottom: "p")
    // Latest failing leaves Top's pages and Photos' page as they were.
    let topState = try await store.snapshot(top).state
    #expect(topState.entries.map(\.id.entryID) == ["t1", "t2", "t3"])
    #expect(topState.cursors[.bottom]?.token == "t2")
    #expect(topState.loads[.refresh] != .failed(.transport))
    let photoState = try await store.snapshot(photos).state
    #expect(photoState.entries.map(\.id.entryID) == ["p1"])
    #expect(photoState.cursors[.bottom]?.token == "p")
  }

  @Test func switchingTheSignedInAccountRefusesTheOldAccountsPages() async throws {
    let store = TimelineStore()
    let raw = author("river_photo").query(keywords: "杭州")
    let view = try await store.bind(slotID: UUID(), query: search(raw), account: account)
    let pending = try await store.begin(.refresh, binding: view)
    await store.synchronizeAccount(AccountRef(id: account.id, sessionGeneration: 2))
    await #expect(throws: OwnershipError.self) { try await commit(store, pending, ["late"]) }
    await #expect(throws: OwnershipError.self) { try await store.snapshot(view) }
    // Another account's search is its own query, even for the same author and keywords.
    let other = AccountRef(id: AccountID(userID: "fixture-other"), sessionGeneration: 1)
    #expect(search(raw, account: other) != search(raw))
    await #expect(throws: OwnershipError.self) {
      try await store.bind(slotID: UUID(), query: search(raw), account: other)
    }
  }
}
