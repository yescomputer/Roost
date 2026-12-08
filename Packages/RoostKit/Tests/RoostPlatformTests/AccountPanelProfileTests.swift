import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostProtocol
import Testing

@testable import RoostApplication
@testable import RoostLive
@testable import RoostPlatform
@testable import RoostSynthetic

private actor PanelReadSource: TimelineDataSource {
  var requests = 0
  func fetch(_ ticket: TimelineLoadTicket) throws -> TimelineReadDelivery {
    requests += 1
    throw TimelineReadError.unconfigured
  }
  func validate(_ lease: RequestLease) {}
}

struct AccountPanelProfileTests {
  @Test func syntheticProfileSaveUpdatesTheColdPanelAndRetainsItsPagePosition() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let writesDirectory = root.appendingPathComponent("synthetic-writes", isDirectory: true)
    let otherWritesDirectory = root.appendingPathComponent(
      "other-synthetic-writes", isDirectory: true)
    let owner = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .user, owner: owner.id.userID)
    let store = TimelineStore()
    let cache = try TimelineFileCache(root: root.appendingPathComponent("cache"))
    let journal = ProfileEditJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(root.appendingPathComponent("journal")))
    try await journal.synchronize([owner])
    let writes = SyntheticWrites(directory: writesDirectory)
    let editor = SyntheticOwnProfileEditor(
      store: store, journal: journal, writes: writes, cache: cache)
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let baseline = try await editor.read(username: "roost_account", owner: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    let entry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "profile"), sortIndex: "profile",
      content: .item(.user(baseline.patch.id)))
    try await store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(query: query, direction: .refresh, instructions: [.pin(entry)]),
        issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation), now: Date())
    try await store.setViewport(ViewportAnchor(entryID: "profile", offset: 12), binding: binding)
    try await cache.write(
      store.archive(binding), ticket: cache.prepareWrite(query: query, owner: owner))
    var fields = baseline.fields
    fields.name = "Updated synthetic profile"
    let result = try await editor.save(fields, baseline: baseline)
    #expect(result.cacheSaved)
    #expect(try await editor.pending(owner: owner) == nil)
    await cache.close()
    let reopened = try TimelineFileCache(root: root.appendingPathComponent("cache"))
    let reader = TimelineReader(store: TimelineStore(), cache: reopened, source: PanelReadSource())
    #expect(try await reader.cachedProfile(owner: owner)?.name == fields.name)
    if case .hit(let saved, _) = try await reopened.read(query: query, owner: owner) {
      #expect(saved.viewport == ViewportAnchor(entryID: "profile", offset: 12))
    } else {
      Issue.record("Missing cold profile cache")
    }
    let restarted = SyntheticWrites(directory: writesDirectory)
    #expect(restarted.profile(account: owner.id) == fields)
    #expect(restarted.profile(account: AccountID(userID: "100002")) == nil)
    #expect(SyntheticWrites(directory: otherWritesDirectory).profile(account: owner.id) == nil)
  }
  @Test func panelProfilesStayInTheirAccountAndNeverReadTheNetwork() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = AccountRef(id: AccountID(userID: "panel-a"), sessionGeneration: 1)
    let other = AccountRef(id: AccountID(userID: "panel-b"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .user, owner: owner.id.userID)
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    let id = UserIdentity(userID: owner.id.userID)
    var user = UserPatch(id: id, fetchedAt: Date())
    user.name = .value("Fixture account")
    user.username = .value("fixture_account")
    let entry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "profile"),
      sortIndex: "profile", content: .item(.user(id)))
    var entities = EntityDelta()
    entities.users = [user]
    try await store.commit(
      NormalizedBatch(
        entities: entities,
        patch: TimelinePatch(query: query, direction: .refresh, instructions: [.pin(entry)]),
        issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(
          account: owner, audience: .xWeb,
          mode: .cookie, revision: 1), queryGeneration: ticket.generation), now: Date())
    let cache = try TimelineFileCache(root: root)
    try await cache.write(
      store.archive(binding), ticket: cache.prepareWrite(query: query, owner: owner))
    let source = PanelReadSource()
    let reader = TimelineReader(store: store, cache: cache, source: source)
    #expect(try await reader.cachedProfile(owner: owner)?.username == "fixture_account")
    #expect(try await reader.cachedProfile(owner: other) == nil)
    await reader.synchronizeAccount(AccountRef(id: owner.id, sessionGeneration: 2))
    await #expect(throws: TimelineCacheError.superseded) {
      try await reader.cachedProfile(owner: owner)
    }
    #expect(await source.requests == 0)
  }
  @Test func syntheticProfilesPinTheHeaderBeforeTheirPosts() async throws {
    let account = AccountID(userID: "100001")
    let query = QueryIdentity(account: account, timeline: .userName, owner: "roost_synthetic")
    let page = try #require(SyntheticTimelines.page(for: query, direction: .refresh))
    let header = try #require(page.header)
    let context = NormalizationContext(query: query, direction: .refresh, responseRevision: "panel")
    let posts = try await page.shape.normalize(
      page.payload, profile: SyntheticTimelines.profile, context: context)
    let profile = try await page.headerShape.normalize(
      header, profile: SyntheticTimelines.profile, context: context)
    let batch = try UserProfileNormalizer.combining(profile, with: posts, reset: true)
    let state = try TimelineReducer.apply(batch.patch, to: TimelineState(query: query))
    #expect(state.entries.first?.id.entryID == UserProfileNormalizer.headerEntryID)
    #expect(state.entries.count > 1)
  }
}
