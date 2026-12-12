import Foundation
import RoostDomain
import RoostIdentity
import RoostTestSupport
import Testing

@testable import RoostUI

private actor HardLaborMemoryStore: FilterRuleStoring {
  private var data: [AccountID: HardLaborFilterList]
  private var local: [AccountID: [FilterRule]]
  private var keywords: [AccountID: [KeywordFilterScope: KeywordFilterList]]
  private var unreadable: [AccountID: [String]] = [:]
  private var refuses = false
  private var gate: TestSuspension?
  let entered = TestEvents<HardLaborFilterList>()
  init(
    _ data: [AccountID: HardLaborFilterList] = [:],
    local: [AccountID: [FilterRule]] = [:],
    keywords: [AccountID: [KeywordFilterScope: KeywordFilterList]] = [:]
  ) {
    self.data = data
    self.local = local
    self.keywords = keywords
  }
  func markUnreadable(_ owner: AccountID) { unreadable[owner] = [HardLaborFilterList.sourceID] }
  func refuse(_ value: Bool) { refuses = value }
  func hold() { gate = TestSuspension() }
  func release() {
    gate?.release()
    gate = nil
  }
  func storedHardLabor(_ owner: AccountID) -> HardLaborFilterList? { data[owner] }
  func read(owner: AccountRef) async throws -> StoredFilterRules {
    StoredFilterRules(
      local: local[owner.id] ?? [], bundles: [], unreadableSources: unreadable[owner.id] ?? [],
      keywords: keywords[owner.id] ?? [:], hardLabor: data[owner.id] ?? .initial)
  }
  func saveLocal(_ rules: [FilterRule], owner: AccountRef) async throws {}
  func saveBundle(_ bundle: VerifiedFilterBundle, owner: AccountRef) async throws {}
  func removeBundle(_ source: String, owner: AccountRef) async throws {}
  func saveKeywords(_ list: KeywordFilterList, scope: KeywordFilterScope, owner: AccountRef)
    async throws
  {}
  func saveHardLabor(_ list: HardLaborFilterList, owner: AccountRef) async throws {
    if let gate {
      entered.send(list)
      try await gate.wait()
    }
    if refuses { throw FilterRuleStoreError.unsupportedVersion }
    data[owner.id] = list
  }
}

private actor ScriptedHardLaborFetcher: HardLaborListFetching {
  private var result: Result<HardLaborListedSnapshot, HardLaborFetchFailure>
  private var gate: TestSuspension?
  let entered = TestEvents<Date>()
  private(set) var calls = 0

  init(result: Result<HardLaborListedSnapshot, HardLaborFetchFailure>) {
    self.result = result
  }

  func setResult(_ next: Result<HardLaborListedSnapshot, HardLaborFetchFailure>) {
    result = next
  }

  func hold() { gate = TestSuspension() }
  func release() {
    gate?.release()
    gate = nil
  }

  func fetchListed(now: Date) async -> Result<HardLaborListedSnapshot, HardLaborFetchFailure> {
    calls += 1
    if let gate {
      entered.send(now)
      try? await gate.wait()
    }
    return result
  }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct HardLaborFilterTests {
  let account = AccountRef(id: AccountID(userID: "acct-1"), sessionGeneration: 1)
  let other = AccountRef(id: AccountID(userID: "acct-2"), sessionGeneration: 1)

  @Test func onByDefaultToggleFetchesSavesPreservesCacheOnDisableAndKeepsPreviousListOnFailure()
    async throws
  {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let store = HardLaborMemoryStore()
    let fetcher = ScriptedHardLaborFetcher(
      result: .success(HardLaborListedSnapshot(handles: ["SpamBot", "bot_2"], fetchedAt: now)))
    let model = FilterRulesModel(
      store: store, hardLabor: fetcher, owner: account, now: { now })
    try await waitForObservation {
      model.state == .ready && model.filters.hardLabor.matches("spambot")
    }
    #expect(model.hardLabor.enabled && model.hardLaborStatus == nil)
    #expect(await fetcher.calls == 1)
    #expect(await model.setHardLaborEnabled(false, owner: account) == .disabled)
    #expect(model.filters.hardLabor.isEmpty)

    let rev0 = model.filters.revision
    #expect(await model.setHardLaborEnabled(true, owner: account) == .updated(count: 2))
    #expect(model.hardLabor.enabled && model.hardLabor.handles == ["bot_2", "spambot"])
    #expect(model.filters.hardLabor.matches("SPAMBOT"))
    #expect(model.filters.revision > rev0)
    #expect(model.hardLaborStatus == .updated(count: 2))

    await fetcher.setResult(.failure(.network))
    #expect(await model.updateHardLabor() == .failed(.network))
    #expect(model.hardLabor.handles == ["bot_2", "spambot"])
    #expect(model.filters.hardLabor.matches("bot_2"))
    #expect(model.hardLaborStatus == .failed(.network))

    #expect(await model.setHardLaborEnabled(false, owner: account) == .disabled)
    #expect(!model.hardLabor.enabled)
    #expect(model.hardLabor.handles == ["bot_2", "spambot"])
    #expect(model.filters.hardLabor.isEmpty)
  }

  @Test func disablingOrInvalidatingDiscardsInFlightFetchAndStaleCacheRefreshesSilently()
    async throws
  {
    let old = Date(timeIntervalSince1970: 1_700_000_000)
    let now = old.addingTimeInterval(HardLaborFilterList.refreshInterval + 60)
    let store = HardLaborMemoryStore([
      account.id: HardLaborFilterList(enabled: true, handles: ["old_bot"], updatedAt: old)
    ])
    let fetcher = ScriptedHardLaborFetcher(
      result: .success(HardLaborListedSnapshot(handles: ["fresh_bot"], fetchedAt: now)))
    let model = FilterRulesModel(
      store: store, hardLabor: fetcher, owner: account, now: { now })
    try await waitForObservation {
      model.state == .ready && model.filters.hardLabor.matches("fresh_bot")
    }
    #expect(model.hardLabor.handles == ["fresh_bot"])
    #expect(model.hardLaborStatus == nil)

    await fetcher.hold()
    await fetcher.setResult(
      .success(HardLaborListedSnapshot(handles: ["late_bot"], fetchedAt: now)))
    let inFlight = Task { await model.updateHardLabor() }
    _ = try await fetcher.entered.next()
    #expect(await model.setHardLaborEnabled(false, owner: account) == .disabled)
    await fetcher.release()
    #expect(await inFlight.value == .discarded)
    #expect(!model.hardLabor.enabled && model.filters.hardLabor.isEmpty)

    await fetcher.hold()
    let wrongAccount = FilterRulesModel(
      store: store, hardLabor: fetcher, owner: account, now: { now })
    try await waitForObservation { wrongAccount.state == .ready }
    #expect(await wrongAccount.setHardLaborEnabled(true, owner: other) == .discarded)
    await fetcher.release()
    wrongAccount.invalidate()
  }

  @Test func initialLoadPublishesMatchersEvenWithRejectedRulesAndQueuedToggleWins() async throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let brokenRule = FilterRule(
      id: "broken", order: 0, expression: FilterExpression(kind: .pattern, source: ".*"))
    let store = HardLaborMemoryStore(
      [
        account.id: HardLaborFilterList(
          enabled: true, handles: ["bot_a", "bot_b"], updatedAt: now)
      ],
      local: [account.id: [brokenRule]],
      keywords: [
        account.id: [
          .feed: try KeywordFilterList(text: "feedword"),
          .replies: try KeywordFilterList(text: "replyword"),
        ]
      ])
    let model = FilterRulesModel(store: store, owner: account, now: { now })
    try await waitForObservation { model.state == .ready }
    #expect(model.storedRejections.map(\.reason) == [.matchesEmptyText])
    #expect(model.filters.feedKeywords.matches("FEEDWORD"))
    #expect(model.filters.replyKeywords.matches("REPLYWORD"))
    #expect(model.filters.hardLabor.matches("BOT_A"))

    await store.refuse(true)
    #expect(await model.setHardLaborEnabled(false, owner: account) == .saveFailed)
    #expect(model.saveFailed && model.hardLaborStatus == .saveFailed)
    #expect(model.hardLabor.enabled && model.filters.hardLabor.matches("bot_a"))
    await store.refuse(false)

    await store.hold()
    let disable = Task { await model.setHardLaborEnabled(false, owner: account) }
    let firstWrite = try await store.entered.next()
    #expect(!firstWrite.enabled && firstWrite.handles == ["bot_a", "bot_b"])
    let queued = TestEvents<Int>()
    let reenable = Task {
      queued.send(1)
      return await model.setHardLaborEnabled(true, owner: account)
    }
    _ = try await queued.next()
    await store.release()

    #expect(await disable.value == .discarded)
    #expect(await reenable.value == .enabled)
    #expect(model.hardLabor.enabled && model.hardLabor.handles == ["bot_a", "bot_b"])
    #expect(model.filters.hardLabor.matches("bot_b"))
    #expect(await store.storedHardLabor(account.id)?.enabled == true)
    #expect(!model.saveFailed)
  }

  @Test func projectionCollapsesPostsRepliesAndRepostsWithoutHidingQuotesOrEditHistory()
    async throws
  {
    let matcher = HardLaborHandleMatcher(handles: ["spam_bot", "repost_bot"])
    let home = QueryIdentity(account: account.id, timeline: .home)
    let detail = QueryIdentity(account: account.id, timeline: .post, owner: "focal")
    let history = QueryIdentity(account: account.id, timeline: .editHistory, owner: "focal")

    let spamRow = makeRow(entryID: "e1", query: home, post: makePost(id: "p1", author: "Spam_Bot"))
    let repostRow = makeRow(
      entryID: "e2", query: home,
      post: makePost(id: "p2", author: "human", repostedBy: "@repost_bot"))
    let quoteRow = makeRow(
      entryID: "e3", query: home,
      post: makePost(id: "p3", author: "human", quotedAuthor: "spam_bot"))
    let explicitWarn = makeRow(
      entryID: "e4", query: home,
      post: makePost(
        id: "p4", author: "spam_bot",
        filtered: FilterNotice(rule: "r1", source: "local", summary: "custom")))
    let normalRow = makeRow(entryID: "e5", query: home, post: makePost(id: "p5", author: "human"))

    let projected = try HardLaborTimelineProjection(
      [spamRow, repostRow, quoteRow, explicitWarn, normalRow], query: home, matcher: matcher
    ).rows
    #expect(projected.count == 5)
    #expect(
      notice(of: projected[0])
        == FilterNotice(
          rule: HardLaborFilterList.sourceID, source: HardLaborFilterList.sourceID,
          summary: "hard-labor (@spam_bot)"))
    #expect(
      notice(of: projected[1])
        == FilterNotice(
          rule: HardLaborFilterList.sourceID, source: HardLaborFilterList.sourceID,
          summary: "hard-labor (@repost_bot)"))
    #expect(notice(of: projected[2]) == nil)
    #expect(
      notice(of: projected[3])
        == FilterNotice(rule: "r1", source: "local", summary: "custom"))
    #expect(notice(of: projected[4]) == nil)

    let replyRow = makeRow(
      entryID: "r1", query: detail, post: makePost(id: "p6", author: "spam_bot"))
    let projectedDetail = try HardLaborTimelineProjection(
      [replyRow], query: detail, matcher: matcher
    ).rows
    #expect(notice(of: projectedDetail[0])?.summary == "hard-labor (@spam_bot)")

    let projectedHistory = try HardLaborTimelineProjection(
      [spamRow], query: history, matcher: matcher
    ).rows
    #expect(notice(of: projectedHistory[0]) == nil)
  }

  private func makePost(
    id: String, author: String, repostedBy: String? = nil, quotedAuthor: String? = nil,
    filtered: FilterNotice? = nil
  ) -> PostRowModel {
    PostRowModel(
      id: PostIdentity(postID: id), owner: account, revision: 1,
      author: UserRowModel(
        id: UserIdentity(userID: "u-\(author)"), name: author, username: author, avatar: nil,
        bio: nil, followers: nil, following: nil, available: true),
      text: AttributedString("hello"), createdAt: nil, counts: [:], media: [],
      quote: quotedAuthor.map {
        QuoteRowModel(
          id: PostIdentity(postID: "q-\(id)"), author: $0, text: AttributedString("quoted"),
          available: true, username: $0)
      },
      repostedBy: repostedBy, article: nil, available: true,
      viewer: [:], filtered: filtered)
  }

  private func makeRow(entryID: String, query: QueryIdentity, post: PostRowModel)
    -> TimelineEntryRow
  {
    TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: entryID), pinned: false,
      children: [TimelineChildRow(id: entryID, content: .post(post))],
      occurrences: [])
  }

  private func notice(of row: TimelineEntryRow) -> FilterNotice? {
    guard case .post(let post) = row.children.first?.content else { return nil }
    return post.filtered
  }
}
