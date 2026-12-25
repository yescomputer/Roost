import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

actor PrivacyPreferencesStore: PreferenceStoring {
  private var values: [PreferenceScope: [RoostDomain.PreferenceKey: String]] = [:]
  func synchronize(_ owner: AccountRef) async {}
  func read(_ scope: PreferenceScope, owner: AccountRef?) async throws -> PreferenceSnapshot {
    PreferenceSnapshot(scope: scope, values: values[scope] ?? [:])
  }
  func write(
    _ value: String, key: RoostDomain.PreferenceKey, scope: PreferenceScope, owner: AccountRef?
  ) async throws -> PreferenceSnapshot {
    guard key.accepts(scope) else { throw PreferenceError.wrongScope }
    values[scope, default: [:]][key] = value
    return try await read(scope, owner: owner)
  }
}

@MainActor
struct ReadingPrivacyTests {
  private let owner = AccountRef(id: AccountID(userID: "me"), sessionGeneration: 1)

  private actor Searches: SearchHistoryStoring {
    var entries = [RecentSearch(id: UUID(), term: "saved", filter: .top, lastUsedAt: Date())]
    var writes = 0
    var reads = 0
    func synchronize(_ owner: AccountRef) async {}
    func read(owner: AccountRef) async throws -> [RecentSearch] {
      reads += 1
      return entries
    }
    func record(_ term: String, filter: SearchResultFilter, owner: AccountRef) async throws
      -> [RecentSearch]
    {
      writes += 1
      entries.insert(
        RecentSearch(id: UUID(), term: term, filter: filter, lastUsedAt: Date()), at: 0)
      return entries
    }
    func clear(owner: AccountRef) async throws { entries = [] }
    func remove(_ id: UUID, owner: AccountRef) async throws -> [RecentSearch] {
      entries.removeAll { $0.id == id }
      return entries
    }
  }

  private func waitFor(_ condition: () -> Bool) async throws {
    for _ in 0..<200 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    try #require(condition())
  }

  @Test func searchPrivacyGatesReadsWritesAndSuggestionsAcrossReloads() async throws {
    let store = PrivacyPreferencesStore()
    let prefs = PreferencesModel(store: store)
    let searches = Searches()
    let history = SearchHistoryModel(store: searches, owner: owner, preferences: prefs)
    prefs.select(owner)
    history.record("before loading", filter: .top)
    try await waitFor { history.enabled }
    history.reload()
    try await waitFor { !history.loading }
    #expect(history.entries.map(\.term) == ["saved"])
    history.record("visible", filter: .people)
    try await waitFor { history.entries.first?.term == "visible" }

    prefs.set(.saveSearchHistory, value: "off", owner: owner)
    #expect(history.entries.isEmpty)
    #expect(history.matches("sav").isEmpty)
    history.record("private", filter: .top)
    history.reload()
    await prefs.flush()
    #expect(await searches.reads == 1)
    let next = prefs.scoped(for: owner)
    try await waitFor { next.accountState == .ready }
    #expect(!next.saveSearchHistory)
    prefs.set(.saveSearchHistory, value: "on", owner: owner)
    history.reload()
    try await waitFor { !history.loading }
    #expect(history.entries.map(\.term) == ["visible", "saved"])
    #expect(await searches.writes == 1)

    prefs.set(.saveSearchHistory, value: "off", owner: owner)
    history.clear()
    try await waitFor { !history.clearing }
    #expect(await searches.entries.isEmpty)
    await prefs.flush()
    prefs.select(AccountRef(id: AccountID(userID: "other"), sessionGeneration: 1))
    try await waitFor { prefs.accountState == .ready }
    #expect(prefs.saveSearchHistory)
    #expect(!history.enabled)
    history.invalidate()
    #expect(history.entries.isEmpty)
  }

  private func post(
    _ id: String, ai: Bool = false, paid: Bool = false, user: String = "other",
    followed: Bool = false, bookmarked: Bool = false
  ) -> PostRowModel {
    let author = UserRowModel(
      id: UserIdentity(userID: user), name: user, username: nil, avatar: nil, bio: nil,
      followers: nil, following: nil, available: true, followed: followed)
    return PostRowModel(
      id: PostIdentity(postID: id), owner: owner, revision: 1, author: author,
      text: AttributedString("AI"), createdAt: nil, counts: [:], media: [], quote: nil,
      repostedBy: nil, article: nil, available: true, viewer: [.bookmarked: bookmarked],
      disclosure: ai || paid ? ContentDisclosure(paidPromotion: paid, aiGeneratedMedia: ai) : nil)
  }

  @Test func confirmedFeedbackSurvivesNewEntryAndRefreshUntilRootUndo() async throws {
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "ranked")
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let position = FeedbackPosition(binding: binding, generation: 1, entryID: "before")
    let action = TimelineFeedback.Action(
      id: "hide", type: "DontLike", prompt: "", confirmation: "", childKeys: [], hasUndo: true,
      encodedFeedbackRequest: nil, percentEncodedQuery: "")
    var state = FeedbackState(
      position: position, tree: .init(roots: ["hide"], actions: ["hide": action]))
    let target = post("hidden")
    state.subject = target.id
    func visible(_ entry: String, _ generation: UInt64, in feed: QueryIdentity) -> [String] {
      var options = ReadingProjectionOptions()
      options.recommendations = HiddenRecommendations(
        states: [position: state], query: feed, owner: owner, generation: generation)
      let row = TimelineEntryRow(
        id: .init(query: feed, entryID: entry), pinned: false,
        children: [
          TimelineChildRow(id: "one", content: .post(target)),
          TimelineChildRow(id: "two", content: .post(post("kept"))),
        ], occurrences: [])
      return ReadingProjection([row], options: options).rows.flatMap { $0.children.map(\.id) }
    }
    state.uncertain = true
    #expect(visible("after", 2, in: query) == ["one", "two"])
    struct AcknowledgedAfterRefresh: TimelineFeedbackServing {
      let initial: FeedbackState
      func state(_ position: FeedbackPosition) async -> FeedbackState? { initial }
      func perform(_ position: FeedbackPosition, key: String?, undo: Bool, retryUnknown: Bool)
        async -> FeedbackState?
      {
        var ack = initial
        ack.stack = undo ? [] : ["hide"]
        ack.result = .init(outcome: .confirmed(.ack), dispatched: true, value: !undo)
        unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
        return ack
      }
    }
    state.uncertain = false
    let feedback = TimelineFeedbackModel(
      source: AcknowledgedAfterRefresh(initial: state), owner: owner)
    await Task { await feedback.perform(position, key: "hide") }.value
    state = try #require(feedback.states[position])
    #expect(visible("after", 2, in: query) == ["two"])
    await Task { await feedback.perform(position, undo: true) }.value
    state = try #require(feedback.states[position])
    #expect(visible("after", 2, in: query) == ["one", "two"])
    state.stack = ["hide", "reason"]
    #expect(visible("before", 1, in: query) == ["one", "two"])
    #expect(visible("before", 2, in: query) == ["two"])
    #expect(visible("after", 2, in: query) == ["two"])
    #expect(
      visible("after", 2, in: .init(account: owner.id, timeline: .home, sort: "latest")) == [
        "one", "two",
      ])
    state.stack.removeLast()
    #expect(visible("after", 2, in: query) == ["two"])
    state.stack.removeLast()
    #expect(visible("after", 2, in: query) == ["one", "two"])
  }

  @Test func filtersAreIndependentAndPreserveVisibleModuleIdentities() async throws {
    let prefs = PreferencesModel(store: PrivacyPreferencesStore())
    prefs.select(owner)
    try await waitFor { prefs.accountState == .ready }
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let entry = EntryIdentity(query: query, entryID: "entry")
    let posts = [
      post("ai", ai: true), post("paid", paid: true), post("plain"),
      post("both", ai: true, paid: true, followed: true), post("mine", ai: true, user: "me"),
      post("saved", ai: true, bookmarked: true), post("following", ai: true, followed: true),
    ]
    let row = TimelineEntryRow(
      id: entry, pinned: false,
      children: posts.map { TimelineChildRow(id: $0.id!.postID, content: .post($0)) },
      occurrences: posts.map {
        OccurrenceIdentity(entry: entry, post: $0.id!, sortIndex: "1", childID: $0.id!.postID)
      }, moduleTitle: "Group", windowGaps: ["ai"], focalChildID: "plain")
    func visible() throws -> TimelineEntryRow {
      let options = prefs.readingProjection(for: owner, home: true, query: query)
      return try #require(ReadingProjection([row], options: options).rows.first)
    }
    #expect(try visible() == row)
    prefs.set(.hideAIPosts, value: "on", owner: owner)
    #expect(try visible().children.map(\.id) == ["paid", "plain", "mine"])
    prefs.set(.keepFollowedAI, value: "on", owner: owner)
    prefs.set(.keepBookmarkedAI, value: "on", owner: owner)
    #expect(try visible().children.map(\.id).contains("both"))
    prefs.set(.hidePaidPosts, value: "on", owner: owner)
    let filtered = try visible()
    #expect(filtered.children.map(\.id) == ["plain", "mine", "saved", "following"])
    #expect(filtered.occurrences.compactMap(\.childID) == filtered.children.map(\.id))
    #expect(filtered.windowGaps == ["plain"])
    #expect(filtered.moduleTitle == "Group")
    #expect(filtered.focalChildID == "plain")
    for kind in [
      TimelineKind.home, .list, .community, .communityMedia, .communitySearch, .communitiesFeed,
      .communitiesExplore, .topic, .custom, .search,
    ] {
      let feed = QueryIdentity(account: owner.id, timeline: kind)
      let options = prefs.readingProjection(for: owner, home: kind == .home, query: feed)
      let onlyAI = TimelineEntryRow(
        id: EntryIdentity(query: feed, entryID: "only"), pinned: false,
        children: [row.children[0]], occurrences: [])
      #expect(ReadingProjection([onlyAI], options: options).rows.isEmpty, "AI in \(kind)")
      let onlyPaid = TimelineEntryRow(
        id: EntryIdentity(query: feed, entryID: "paid"), pinned: false,
        children: [row.children[1]], occurrences: [])
      #expect(ReadingProjection([onlyPaid], options: options).rows.isEmpty, "Paid in \(kind)")
    }
    for kind in [TimelineKind.post, .bookmarks, .userPosts, .notifications, .editHistory] {
      let other = QueryIdentity(account: owner.id, timeline: kind)
      #expect(
        prefs.readingProjection(for: owner, home: false, query: other).disclosures
          == DisclosureFilters())
    }
    prefs.set(.hideAIPosts, value: "off", owner: owner)
    #expect(try visible().children.map(\.id) == ["ai", "plain", "mine", "saved", "following"])
    await prefs.flush()
    let restored = prefs.scoped(for: owner)
    try await waitFor { restored.accountState == .ready }
    #expect(restored.disclosureFilters == prefs.disclosureFilters)
  }

  @Test func outgoingLinksUseDevicePreferenceAndTransferByScope() async throws {
    let root = PreferencesModel(store: PrivacyPreferencesStore())
    await root.loadDevice()
    let prefs = root.scoped(for: owner)
    try await waitFor { prefs.accountState == .ready }
    let link = try #require(URL(string: "https://example.org/?id=2&utm_medium=feed"))
    #expect(prefs.outgoingLink(link).absoluteString == "https://example.org/?id=2")
    let author = try #require(post("link").author)
    var profile = author
    profile.website = link
    func copiedWebsite() -> String? {
      ProfileCopyValue.values(profile, stripTracking: prefs.stripLinkTracking).first {
        $0.id == .website
      }?.value
    }
    #expect(copiedWebsite() == "https://example.org/?id=2")
    prefs.set(.stripLinkTracking, value: "off")
    #expect(prefs.outgoingLink(link) == link)
    #expect(copiedWebsite() == link.absoluteString)
    await prefs.flush()
    let device = try PreferenceTransfer.decode(PreferenceTransfer.encode(prefs.transferSnapshot()))
    let account = try PreferenceTransfer.decode(
      PreferenceTransfer.encode(prefs.transferSnapshot(owner: owner)))
    #expect(device.values[.stripLinkTracking] == "off")
    #expect(account.values[.stripLinkTracking] == nil)
    #expect(account.values[.saveSearchHistory] == "on")
    #expect(account.values[.hideAIPosts] == "off")
    #expect(account.values[.hidePaidPosts] == "off")
  }
}
