import Foundation
import Observation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostPersistence
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import RoostText
import Testing

@testable import RoostUI

/// Stores rules in memory; a save can be held to deliver its result late.
private actor MemoryFilterStore: FilterRuleStoring {
  private struct Refused: Error {}
  private var rules: [AccountID: [FilterRule]] = [:]
  private var bundles: [AccountID: [String: VerifiedFilterBundle]] = [:]
  private(set) var saves: [(AccountID, [FilterRule])] = []
  private var held = false
  private var refusesBundles = false
  private var refusesLocal = false
  private var waiting: CheckedContinuation<Void, Never>?

  init(_ rules: [AccountID: [FilterRule]] = [:]) { self.rules = rules }
  func hold() { held = true }
  func release() {
    held = false
    waiting?.resume()
    waiting = nil
  }
  func refuseBundles(_ refuses: Bool = true) { refusesBundles = refuses }
  func refuseLocal(_ refuses: Bool) { refusesLocal = refuses }
  var saveCount: Int { saves.count }
  func bundleVersions(_ owner: AccountID) -> [String: String] {
    (bundles[owner] ?? [:]).mapValues(\.manifest.version)
  }

  func read(owner: AccountRef) async throws -> StoredFilterRules {
    StoredFilterRules(
      local: rules[owner.id] ?? [],
      bundles: (bundles[owner.id] ?? [:]).values.sorted {
        $0.manifest.source.id.utf8.lexicographicallyPrecedes($1.manifest.source.id.utf8)
      }, unreadableSources: [])
  }
  func saveLocal(_ rules: [FilterRule], owner: AccountRef) async throws {
    if held { await withCheckedContinuation { waiting = $0 } }
    if refusesLocal { throw Refused() }
    self.rules[owner.id] = rules
    saves.append((owner.id, rules))
  }
  func saveBundle(_ bundle: VerifiedFilterBundle, owner: AccountRef) async throws {
    if held { await withCheckedContinuation { waiting = $0 } }
    if refusesBundles { throw Refused() }
    bundles[owner.id, default: [:]][bundle.manifest.source.id] = bundle
  }
  func removeBundle(_ source: String, owner: AccountRef) async throws {
    bundles[owner.id]?[source] = nil
  }
  func saveKeywords(_ list: KeywordFilterList, scope: KeywordFilterScope, owner: AccountRef)
    async throws
  {}
}

/// Serves one commit per file and turns its words into keyword rules; the lookup can be held.
private actor ScriptedRuleLists: FilterRuleListFetching {
  private var commits: [String: String] = [:]
  private var words: [String: [String]] = [:]
  private var failure: GitHubLookupFailure?
  private var held = false
  private var waiting: CheckedContinuation<Void, Never>?
  private var entered: CheckedContinuation<Void, Never>?
  private(set) var verifications = 0

  func publish(_ file: GitHubRuleFile, commit: String, words: [String]) {
    commits[file.sourceID] = commit
    self.words[commit] = words
  }
  func fail(_ failure: GitHubLookupFailure?) { self.failure = failure }
  func hold() { held = true }
  func waitUntilHeld() async {
    if waiting != nil { return }
    await withCheckedContinuation { entered = $0 }
  }
  func release() {
    held = false
    waiting?.resume()
    waiting = nil
  }

  func pin(_ file: GitHubRuleFile, source: FilterRuleSource) async -> Result<
    FilterRuleBundleManifest, GitHubLookupFailure
  > {
    if held {
      await withCheckedContinuation { continuation in
        waiting = continuation
        entered?.resume()
        entered = nil
      }
    }
    if let failure { return .failure(failure) }
    guard let commit = commits[file.sourceID] else { return .failure(.notFound) }
    let url = URL(
      string:
        "https://raw.githubusercontent.com/\(file.owner)/\(file.repository)/\(commit)/\(file.path)"
    )!
    return .success(
      FilterRuleBundleManifest(
        source: source, version: commit,
        resources: [
          .init(
            name: file.path, url: url, byteCount: 1,
            digest: .gitBlobSHA1(String(repeating: "a", count: 40)), format: file.format)
        ], github: file))
  }

  func verify(_ manifest: FilterRuleBundleManifest, now: Date) async -> Result<
    VerifiedFilterBundle, FilterBundleFailure
  > {
    verifications += 1
    let name = manifest.resources[0].name
    let rules = (words[manifest.version] ?? []).enumerated().map { index, word in
      FilterRule(
        id: "\(name):\(index + 1)", source: manifest.source, order: index,
        expression: FilterExpression(kind: .keyword, source: word))
    }
    return .success(VerifiedFilterBundle(manifest: manifest, rules: rules, verifiedAt: now))
  }
}

private enum RuleListTestFailure: Error { case unexpectedOutcome }

@MainActor private func settle(_ condition: @MainActor () -> Bool) async throws {
  try await waitForObservation(condition)
  #expect(condition())
}

@Suite(.timeLimit(.minutes(1))) struct FilterPresentationTests {
  private let account = AccountRef(id: AccountID(userID: "filter-account"), sessionGeneration: 1)
  private var query: QueryIdentity { QueryIdentity(account: account.id, timeline: .home) }

  @Test @MainActor func editingLocalRulePreservesIdentityAndPersistsTheNewMatchAndAction()
    async throws
  {
    let original = FilterRule(
      id: "SYNTHETIC-edit", order: 7, priority: 3,
      expression: FilterExpression(kind: .keyword, source: "spoiler"),
      fields: .text, action: .hide)
    let store = MemoryFilterStore([account.id: [original]])
    let model = FilterRulesModel(store: store, owner: account)
    try await settle { model.state == .ready }
    let result = await model.saveRule(
      FilterExpression(kind: .keyword, source: "ending", caseInsensitive: false),
      action: .warn, fields: .all, replacing: original, owner: account)
    #expect(result == .saved)
    let saved = try #require(model.local.first)
    #expect(saved.id == "SYNTHETIC-edit" && saved.order == 7 && saved.priority == 3)
    #expect(saved.fields == .all && saved.action == .warn && !saved.expression.caseInsensitive)
    #expect(model.filters.rules.decision(FilterSubject(text: "spoiler")) == nil)
    #expect(model.filters.rules.decision(FilterSubject(text: "ending"))?.rule.action == .warn)
    #expect(model.filters.rules.decision(FilterSubject(text: "ENDING")) == nil)
    let reopened = FilterRulesModel(store: store, owner: account)
    try await settle { reopened.state == .ready }
    #expect(reopened.local == [saved])
    #expect(
      reopened.filters.rules.decision(FilterSubject(text: "ending"))?.rule.id == "SYNTHETIC-edit")
  }

  @Test @MainActor func invalidFailedAndStaleEditsKeepThePreviousLocalRule() async throws {
    let original = keyword("spoiler")
    let store = MemoryFilterStore([account.id: [original]])
    let model = FilterRulesModel(store: store, owner: account)
    try await settle { model.state == .ready }
    #expect(
      await model.saveRule(
        FilterExpression(kind: .pattern, source: ".*"), action: .hide, fields: .text,
        replacing: original, owner: account) == .rejected)
    #expect(model.local == [original])
    #expect(await store.saveCount == 0)
    await store.refuseLocal(true)
    #expect(
      await model.saveRule(
        FilterExpression(kind: .keyword, source: "ending"), action: .warn, fields: .all,
        replacing: original, owner: account) == .failed)
    #expect(model.local == [original] && model.saveFailed && !model.saving)
    #expect(model.filters.rules.decision(FilterSubject(text: "spoiler"))?.rule.action == .hide)
    await store.refuseLocal(false)
    model.remove(original.id)
    try await settle { !model.saving }
    #expect(
      await model.saveRule(
        original.expression, action: .hide, fields: .text, replacing: original, owner: account)
        == .changed)
    #expect(model.local.isEmpty)
    #expect(await store.saveCount == 1)
    let other = AccountRef(id: account.id, sessionGeneration: 2)
    #expect(
      await model.saveRule(
        original.expression, action: .hide, fields: .text, replacing: nil, owner: other)
        == .discarded)
    #expect(try await store.read(owner: account).local.isEmpty)
  }

  @Test @MainActor func editModeCanDeleteMultipleLocalRulesInOneSave() async throws {
    let store = MemoryFilterStore([account.id: [keyword("one"), keyword("two"), keyword("three")]])
    let model = FilterRulesModel(store: store, owner: account)
    try await settle { model.state == .ready }
    model.remove(["one", "three"])
    try await settle { !model.saving }
    #expect(model.local.map(\.id) == ["two"])
    #expect(await store.saveCount == 1)
    #expect(try await store.read(owner: account).local.map(\.id) == ["two"])
  }

  private func keyword(_ text: String, action: FilterAction = .hide, fields: FilterFields = .text)
    -> FilterRule
  {
    FilterRule(
      id: text, order: 0, expression: FilterExpression(kind: .keyword, source: text),
      fields: fields, action: action)
  }

  /// Three entries: a plain post, a post by a muted handle, and a post quoting another.
  private func seed(_ store: TimelineStore) async throws -> TimelineBinding {
    let binding = try await store.bind(slotID: UUID(), query: query, account: account)
    let ticket = try await store.begin(.refresh, binding: binding)
    var entities = EntityDelta()
    let posts: [(String, String, String, PostIdentity?)] = [
      ("p1", "Big spoiler ahead", "alpha", nil),
      ("p2", "Totally fine", "spam_bot", nil),
      ("p3", "Look at this", "alpha", PostIdentity(postID: "p4")),
      ("p4", "The plot leaked", "beta", nil),
    ]
    for (id, text, handle, quote) in posts {
      let author = UserIdentity(userID: "user-" + handle)
      var post = PostPatch(id: PostIdentity(postID: id))
      post.author = .value(author)
      post.content = .value(
        .plain(TextDocument(rawText: text, textRevision: text, indexUnit: .unicodeScalar)))
      if let quote { post.quote = .value(.present(quote)) }
      entities.posts.append(post)
      var user = UserPatch(id: author, fetchedAt: Date())
      user.name = .value(handle.capitalized)
      user.username = .value(handle)
      entities.users.append(user)
      entities.postViewers.append(
        PostViewerPatch(
          account: account.id, post: PostIdentity(postID: id), fields: [:],
          visibility: .value(.visible)))
    }
    let entries = ["p1", "p2", "p3"].enumerated().map { index, id in
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "entry-" + id), sortIndex: String(9 - index),
        content: .item(.post(.present(PostIdentity(postID: id)), repost: nil)))
    }
    try await store.commit(
      NormalizedBatch(
        entities: entities,
        patch: TimelinePatch(
          query: query, direction: .refresh, instructions: [.add(entries)], cursors: [:]),
        issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation), now: Date())
    return binding
  }

  private func posts(_ rows: [TimelineEntryRow]) -> [(String, FilterNotice?)] {
    rows.flatMap(\.children).compactMap {
      if case .post(let post) = $0.content { (post.id?.postID ?? "", post.filtered) } else { nil }
    }
  }

  @Test func projectionHidesCollapsesAndChecksQuotedPosts() async throws {
    let store = TimelineStore()
    let binding = try await seed(store)
    let projector = TimelineProjector()
    let all = try await projector.project(store.snapshot(binding))
    #expect(posts(all).map(\.0) == ["p1", "p2", "p3"])
    let rules = try FilterRuleSet.compile([
      keyword("spoiler"), keyword("spam_bot", action: .warn, fields: .authorHandle),
      keyword("leaked"),
    ]).get()
    let filtered = try await projector.project(store.snapshot(binding), filters: rules)
    // p1 matches its own text; p3 matches through the post it quotes.
    #expect(posts(filtered).map(\.0) == ["p2"])
    #expect(filtered.map(\.id.entryID) == ["entry-p2"])
    #expect(
      posts(filtered).first?.1
        == FilterNotice(rule: "spam_bot", source: "local", summary: "spam_bot"))
    // Hidden posts leave no occurrence behind, so they are never counted as seen.
    #expect(filtered.flatMap(\.occurrences).map(\.post.postID) == ["p2"])
  }

  @Test @MainActor func test_TEXT_11_refusedRulesAreNotSavedAndKeepTheActiveFilters()
    async throws
  {
    let store = MemoryFilterStore([account.id: [keyword("spoiler")]])
    let unbound = FilterRulesModel(store: store)
    #expect(!unbound.filters.settled || unbound.filters.account == nil)
    let model = FilterRulesModel(store: store, owner: account)
    #expect(!model.filters.settled)
    try await settle { model.state == .ready }
    #expect(model.filters.settled)
    #expect(model.filters.rules.rules.map(\.id) == ["spoiler"])
    let loaded = model.filters

    #expect(!model.add(FilterExpression(kind: .pattern, source: ".*")))
    #expect(model.rejection == .matchesEmptyText)
    #expect(FilterSettingsView.message(.matchesEmptyText).contains("hide every post"))
    #expect(!model.add(FilterExpression(kind: .pattern, source: "(?i)leak")))
    #expect(model.rejection == .unsupported(construct: "group option", offset: 0))
    #expect(model.filters == loaded)
    #expect(await store.saveCount == 0)

    #expect(model.add(FilterExpression(kind: .keyword, source: "leak"), action: .warn))
    #expect(model.rejection == nil)
    try await settle { !model.saving }
    #expect(model.local.map(\.expression.source) == ["spoiler", "leak"])
    #expect(model.filters.revision > loaded.revision)
    #expect(model.filters.rules.decision(FilterSubject(text: "a LEAK"))?.rule.action == .warn)
    #expect(await store.saveCount == 1)
    model.remove(model.local[0].id)
    try await settle { !model.saving }
    #expect(model.local.map(\.expression.source) == ["leak"])
  }

  @Test @MainActor func switchingAccountsDropsALateSaveAndStartsUnsettled() async throws {
    let other = AccountRef(id: AccountID(userID: "other-account"), sessionGeneration: 1)
    let store = MemoryFilterStore([other.id: [keyword("other")]])
    let model = FilterRulesModel(store: store, owner: account)
    try await settle { model.state == .ready }
    await store.hold()
    #expect(model.add(FilterExpression(kind: .keyword, source: "late")))
    model.invalidate()
    let otherModel = FilterRulesModel(store: store, owner: other)
    #expect(otherModel.local.isEmpty)
    #expect(!otherModel.filters.settled)
    await store.release()
    try await settle { otherModel.state == .ready }
    // The first account's save still completes for that account only.
    #expect(otherModel.owner == other)
    #expect(otherModel.local.map(\.id) == ["other"])
    #expect(otherModel.filters.account == other.id)
    #expect(otherModel.filters.rules.decision(FilterSubject(text: "late")) == nil)
    #expect(try await store.read(owner: account).local.map(\.expression.source) == ["late"])
  }

  private func ruleFile(_ path: String = "muted.txt") -> GitHubRuleFile {
    GitHubRuleFile(
      owner: "Roost-Synthetic", repository: "rules", path: path, reference: "main",
      format: .keywordLines)!
  }

  @Test @MainActor func test_SETTINGS_06_ruleListsReplaceTheirVersionOnlyAfterACompleteCheck()
    async throws
  {
    let store = MemoryFilterStore([account.id: [keyword("spoiler")]])
    let lists = ScriptedRuleLists()
    let file = ruleFile()
    let id = "github:roost-synthetic/rules/muted.txt"
    #expect(file.sourceID == id)
    await lists.publish(file, commit: "c1", words: ["leaked"])
    let model = FilterRulesModel(store: store, lists: lists, owner: account)
    #expect(model.canFetchRuleLists)
    #expect(await FilterRulesModel(store: store).addRuleList(file) == .discarded)
    try await settle { model.state == .ready }

    #expect(await model.addRuleList(file) == .added)
    #expect(model.bundles.map(\.manifest.source) == [FilterRuleSource(id: id, ordinal: 1)])
    #expect(model.listActivity.isEmpty)
    #expect(
      model.filters.rules.decision(FilterSubject(text: "It leaked"))?.rule.id == "muted.txt:1")
    #expect(model.filters.rules.decision(FilterSubject(text: "A spoiler")) != nil)
    #expect(await store.bundleVersions(account.id) == [id: "c1"])
    #expect(await model.addRuleList(file) == .duplicate)

    // The ref still points to the saved commit, so nothing is downloaded again.
    #expect(await model.updateRuleList(id) == .upToDate)
    #expect(await lists.verifications == 1)
    #expect(model.listStatus[id] == .upToDate)

    await lists.publish(file, commit: "c2", words: ["leaked", "plot"])
    #expect(await model.updateRuleList(id) == .updated)
    #expect(model.bundles.map(\.manifest.version) == ["c2"])
    #expect(model.filters.rules.decision(FilterSubject(text: "The plot")) != nil)
    #expect(await store.bundleVersions(account.id) == [id: "c2"])

    // A failed lookup, a rule that does not compile and a refused save all keep c2.
    await lists.fail(.rateLimited)
    #expect(await model.updateRuleList(id) == .failed(.lookup(.rateLimited)))
    #expect(model.listStatus[id] == .failed(.lookup(.rateLimited)))
    #expect(
      RuleListRow.message(.failed(.lookup(.rateLimited)))?.contains("previous version") == true)
    await lists.fail(nil)
    await lists.publish(file, commit: "c3", words: [""])
    guard case .failed(.verification(.rejectedRules(let reports))) = await model.updateRuleList(id)
    else { throw RuleListTestFailure.unexpectedOutcome }
    #expect(reports.map(\.reason) == [.empty])
    await lists.publish(file, commit: "c4", words: ["other"])
    await store.refuseBundles()
    #expect(await model.updateRuleList(id) == .saveFailed)
    #expect(model.saveFailed)
    #expect(model.bundles.map(\.manifest.version) == ["c2"])
    #expect(await store.bundleVersions(account.id) == [id: "c2"])
    await store.refuseBundles(false)

    // A local rule saved later is compiled together with the list still in use.
    #expect(model.add(FilterExpression(kind: .keyword, source: "ending")))
    try await settle { !model.saving }
    #expect(model.filters.rules.decision(FilterSubject(text: "The plot")) != nil)

    let second = ruleFile("more.txt")
    await lists.publish(second, commit: "d1", words: ["twist"])
    #expect(await model.addRuleList(second) == .added)
    #expect(model.bundles.map(\.manifest.source.ordinal) == [2, 1])

    model.removeRuleList(id)
    try await settle { !model.saving }
    #expect(model.bundles.map(\.manifest.source.id) == [second.sourceID])
    #expect(model.listStatus[id] == nil)
    #expect(model.filters.rules.decision(FilterSubject(text: "The plot")) == nil)
    #expect(model.filters.rules.decision(FilterSubject(text: "A twist")) != nil)
    #expect(await store.bundleVersions(account.id) == [second.sourceID: "d1"])
  }

  @Test @MainActor func lateRuleListResultsAreDroppedAfterRemovalOrAnAccountSwitch()
    async throws
  {
    let other = AccountRef(id: AccountID(userID: "other-account"), sessionGeneration: 1)
    let store = MemoryFilterStore()
    let lists = ScriptedRuleLists()
    let file = ruleFile()
    await lists.publish(file, commit: "c1", words: ["leaked"])
    let model = FilterRulesModel(store: store, lists: lists, owner: account)
    try await settle { model.state == .ready }
    #expect(await model.addRuleList(file) == .added)

    await lists.publish(file, commit: "c2", words: ["plot"])
    await lists.hold()
    let update = Task { await model.updateRuleList(file.sourceID) }
    await lists.waitUntilHeld()
    #expect(model.listActivity[file.sourceID] == .updating)
    model.removeRuleList(file.sourceID)
    try await settle { !model.saving }
    #expect(model.listActivity.isEmpty)
    await lists.release()
    #expect(await update.value == .discarded)
    #expect(model.bundles.isEmpty)
    #expect(model.listStatus.isEmpty)
    #expect(await store.bundleVersions(account.id).isEmpty)

    await lists.hold()
    let add = Task { await model.addRuleList(file) }
    await lists.waitUntilHeld()
    #expect(model.listActivity[file.sourceID] == .adding)
    model.invalidate()
    let otherModel = FilterRulesModel(store: store, lists: lists, owner: other)
    await lists.release()
    #expect(await add.value == .discarded)
    try await settle { otherModel.state == .ready }
    #expect(otherModel.bundles.isEmpty)
    #expect(otherModel.listActivity.isEmpty)
    #expect(await store.bundleVersions(account.id).isEmpty)
    #expect(await store.bundleVersions(other.id).isEmpty)
  }

  @Test(arguments: [false, true]) @MainActor
  func pagesProjectAgainWhenRulesChangeWithoutAnotherRequest(scopedKeywords: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let writer = TimelineStore()
    let binding = try await seed(writer)
    let cache = try TimelineFileCache(root: root)
    let ticket = try await cache.prepareWrite(query: binding.query, owner: binding.account)
    try await cache.write(writer.archive(binding), ticket: ticket)
    let reader = TimelineReader(
      store: TimelineStore(), cache: cache, source: UnconfiguredTimelineDataSource())
    let model = TimelinePageModel()
    model.start(query: query, account: account, reader: reader, refresh: false)
    try await settle { model.rows.count == 3 }
    let rules = try FilterRuleSet.compile([keyword("spoiler")]).get()
    model.applyFilters(
      TimelineFilters(
        account: account.id, revision: 7, rules: scopedKeywords ? .empty : rules, settled: true,
        feedKeywords: scopedKeywords ? try KeywordFilterList(text: "spoiler").makeMatcher() : .empty
      ))
    try await settle { model.rows.count == 2 }
    #expect(posts(model.rows).map(\.0) == ["p2", "p3"])
    // The same revision is not projected twice; an empty set shows everything again.
    model.applyFilters(
      TimelineFilters(account: account.id, revision: 8, rules: .empty, settled: true))
    try await settle { model.rows.count == 3 }
    model.stop()
  }

  @Test @MainActor func consecutiveRapidSavesAndConcurrentRuleListPreserveFinalRuleSet()
    async throws
  {
    let store = MemoryFilterStore()
    let lists = ScriptedRuleLists()
    let file = ruleFile("concurrent.txt")
    await lists.publish(file, commit: "c1", words: ["bundleword"])
    let model = FilterRulesModel(store: store, lists: lists, owner: account)
    try await settle { model.state == .ready }

    // Hold the rule-list fetch while saving consecutive local rules, then release so the
    // bundle check must reconcile against the newer local list without losing either side.
    await lists.hold()
    let addList = Task { await model.addRuleList(file) }
    await lists.waitUntilHeld()

    #expect(
      await model.saveRule(
        FilterExpression(kind: .keyword, source: "first"), action: .hide, fields: .text,
        replacing: nil, owner: account) == .saved)
    let firstRule = try #require(model.local.first)
    #expect(
      await model.saveRule(
        FilterExpression(kind: .keyword, source: "second"), action: .warn, fields: .text,
        replacing: firstRule, owner: account) == .saved)
    #expect(
      await model.saveRule(
        FilterExpression(kind: .keyword, source: "third"), action: .hide, fields: .text,
        replacing: nil, owner: account) == .saved)

    await lists.release()
    #expect(await addList.value == .added)

    #expect(model.local.map(\.expression.source) == ["second", "third"])
    #expect(model.bundles.map(\.manifest.source.id) == [file.sourceID])
    #expect(model.filters.rules.decision(FilterSubject(text: "first")) == nil)
    #expect(model.filters.rules.decision(FilterSubject(text: "second"))?.rule.action == .warn)
    #expect(model.filters.rules.decision(FilterSubject(text: "third"))?.rule.action == .hide)
    #expect(model.filters.rules.decision(FilterSubject(text: "bundleword"))?.rule.action == .hide)
  }
}
