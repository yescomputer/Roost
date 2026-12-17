import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

@testable import RoostPersistence

struct TimelineCacheTests {
  @Test(arguments: [2, 999]) func anotherPageFormatIsIncompatibleBeforePayloadDecode(
    _ version: Int
  ) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let owner = AccountRef(id: .init(userID: "schema-owner"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let seed = try await archive(query: query)
    try await cache.write(seed, ticket: cache.prepareWrite(query: query, owner: owner))
    try RoostCacheDatabase.executeSQL(
      root: root, "UPDATE timeline_page SET format_version = \(version);")
    await cache.close()
    let reopened = try TimelineFileCache(root: root)
    guard case .miss(.incompatible) = try await reopened.read(query: query, owner: owner) else {
      Issue.record("Another page format must not be mistaken for a corrupt current payload")
      return
    }
  }
  @Test func typedQueriesReuseTheLegacyStringCachePaths() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root, policy: policy)
    // SHA256 of the old sorted-key String QueryIdentity JSON, captured independently of location().
    let cases: [(QueryIdentity, String)] = [
      (query, "19514629fd2f4c1cd4274631b6ebcc661bc5c7bc1c81b89a59892ec829f0e5ee"),
      (
        QueryIdentity(
          account: owner.id, timeline: .userName, owner: "OpaQue", child: "media", filter: "photos"),
        "aba1b9612f53da02fd69e45b5ba4f662a27572962df710676acbf945f4641de5"
      ),
      (
        QueryIdentity(
          account: owner.id, timeline: .home, sort: "ranked",
          excludedTopicIDs: ["opaque-topic", "0009007199254740993", "opaque-topic"]),
        "464577932dac9a41528ef9523baafba629d26e9623e5c508aa84ab4a3e7d83b4"
      ),
      (
        QueryIdentity(account: owner.id, timeline: .topic, owner: "opaque-topic"),
        "656bf6ed8a442e96df3607a67c2c80ac2969c6c0f5a34feedda65244196823bb"
      ),
    ]
    let expectedFolder = root.appendingPathComponent("roost-timeline-pages-v1")
      .appendingPathComponent("6d1b8a59260b1b199bbf7240741fb2184deeeaae048d95fc51f6a551c2393f5c")
    for (query, digest) in cases {
      #expect(
        try await cache.location(query) == expectedFolder.appendingPathComponent(digest + ".page")
      )
    }
  }

  @Test func confirmedOwnProfileReachesSavedPagesWithoutChangingPositionsOrOtherAccounts()
    async throws
  {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root, policy: policy)
    var patch = UserPatch(id: UserIdentity(userID: owner.id.userID), fetchedAt: instant)
    patch.name = .value("Before")
    patch.username = .value("owner")
    let old = try await archive(user: patch)
    let ticket = try await cache.prepareWrite(query: query, owner: owner)
    try await cache.write(old, ticket: ticket, now: instant)
    let pending = try await cache.prepareWrite(query: query, owner: owner)
    var value = try #require(old.users.first)
    value.name = "After"
    value.website = nil
    value.fetchedAt = instant.addingTimeInterval(1)
    try await cache.saveOwnProfile(value, owner: owner)
    await #expect(throws: TimelineCacheError.superseded) {
      try await cache.write(old, ticket: pending, now: instant)
    }
    await cache.close()
    let reopened = try TimelineFileCache(root: root, policy: policy)
    let saved = try hit(await reopened.read(query: query, owner: owner, now: instant))
    #expect(saved.users.first?.name == "After")
    #expect(saved.viewport == old.viewport && saved.cursors == old.cursors)
    #expect(saved.fetchedAt == old.fetchedAt)
    var other = UserRecord(id: UserIdentity(userID: "another"))
    other.name = "Wrong account"
    await #expect(throws: TimelineCacheError.wrongOwner) {
      try await reopened.saveOwnProfile(other, owner: owner)
    }
    let delayed = try await reopened.prepareWrite(query: query, owner: owner)
    try await reopened.write(old, ticket: delayed, now: instant)
    #expect(
      try hit(await reopened.read(query: query, owner: owner, now: instant)).users.first?.name
        == "After")
  }
  private let owner = AccountRef(id: AccountID(userID: "fixture-a"), sessionGeneration: 1)
  private var query: QueryIdentity { QueryIdentity(account: owner.id, timeline: .home) }
  private let instant = Date(timeIntervalSince1970: 1_000)
  private var policy: TimelineCachePolicy {
    TimelineCachePolicy(
      readFreshness: 10, retention: 100, cleanupInterval: 50, byteCapacity: 100_000,
      maximumEntryBytes: 50_000, memoryEntries: 2)
  }
  private func root() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  }
  private func archive(
    query: QueryIdentity? = nil, text: String = "entry", date: Date? = nil, user: UserPatch? = nil
  )
    async throws -> TimelineArchive
  {
    let query = query ?? self.query
    let store = TimelineStore()
    let account = AccountRef(id: query.account, sessionGeneration: 1)
    let binding = try await store.bind(slotID: UUID(), query: query, account: account)
    let ticket = try await store.begin(.refresh, binding: binding)
    let entry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: text), sortIndex: "opaque",
      content: .item(.label(text)))
    var entities = EntityDelta()
    if let user { entities.users = [user] }
    let content = user.map { TimelineItemContent.user($0.id) } ?? .label(text)
    let row = TimelineEntry(id: entry.id, sortIndex: entry.sortIndex, content: .item(content))
    try await store.commit(
      NormalizedBatch(
        entities: entities,
        patch: TimelinePatch(
          query: query, direction: .refresh, instructions: [.add([row])],
          cursors: [.bottom: .value(TimelineCursor(token: text))]), issues: []), ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation), now: date ?? instant)
    try await store.setViewport(ViewportAnchor(entryID: text, offset: 12), binding: binding)
    return try await store.archive(binding)
  }
  private func hit(_ result: TimelineCacheRead) throws -> TimelineArchive {
    guard case .hit(let value, _) = result else { throw TestFailure.expectedHit }
    return value
  }
  private enum TestFailure: Error { case expectedHit, halfWrite }

  @Test func profileSectionsRestoreDetailsPositionsAndCursorsWithoutCrossingAccounts() async throws
  {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root, policy: policy)
    await cache.synchronizeAccount(owner)
    var user = UserPatch(id: UserIdentity(userID: "profile"), fetchedAt: instant)
    user.bannerURL = .value(URL(string: "https://example.invalid/banner.png")!)
    user.location = .value("上海")
    user.website = .value(URL(string: "https://example.invalid/")!)
    user.joinedAt = .value(instant)
    user.protected = .value(false)
    let feeds: [(ProfileSection, String)] = [
      (.posts, ""), (.replies, ""), (.media, "photos"), (.media, "videos"),
    ]
    for (section, filter) in feeds {
      let query = QueryIdentity(
        account: owner.id, timeline: .user, owner: "profile", child: section.queryChild,
        filter: filter)
      let ticket = try await cache.prepareWrite(query: query, owner: owner)
      try await cache.write(
        archive(query: query, text: section.rawValue + filter, user: user), ticket: ticket,
        now: instant)
    }
    await cache.close()
    let reopened = try TimelineFileCache(root: root, policy: policy)
    await reopened.synchronizeAccount(owner)
    for (section, filter) in feeds {
      let query = QueryIdentity(
        account: owner.id, timeline: .user, owner: "profile", child: section.queryChild,
        filter: filter)
      let value = try hit(await reopened.read(query: query, owner: owner, now: instant))
      #expect(value.viewport?.entryID == section.rawValue + filter)
      #expect(value.cursors[.bottom]?.token == section.rawValue + filter)
      #expect(value.users.first?.location == "上海")
      #expect(value.users.first?.bannerURL != nil && value.users.first?.protected == false)
      let store = TimelineStore()
      let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
      let replay = try await store.beginReplay(binding)
      try await store.replay(value, ticket: replay)
      let restored = try await store.snapshot(binding)
      #expect(restored.users[user.id]?.website == URL(string: "https://example.invalid/"))
      #expect(restored.users[user.id]?.joinedAt == instant)
    }
    let other = AccountRef(id: AccountID(userID: "another"), sessionGeneration: 1)
    let wrong = QueryIdentity(
      account: other.id, timeline: .user, owner: "profile", child: "replies")
    if case .hit = try await reopened.read(query: wrong, owner: other, now: instant) {
      Issue.record("Cross-account profile cache")
    }
  }

  @Test(arguments: [false, true], [(0, false), (2, false), (3, false), (4, false), (2, true)])
  func diskReplayAndDetailSeedKeepServerTranslationAndCard(
    translatable: Bool, pollConfiguration: (Int, Bool)
  )
    async throws
  {
    let (pollChoices, choiceImages) = pollConfiguration
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = TimelineStore()
    let binding = try await source.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await source.begin(.refresh, binding: binding)
    let id = PostIdentity(postID: "synthetic-translated-post")
    let content = PostContent.plain(
      TextDocument(rawText: "Original text", textRevision: "source-1", indexUnit: .unicodeScalar))
    let translation = PostTranslation(
      text: "原始正文", sourceLanguage: "en", destinationLanguage: "zh")
    var post = PostPatch(id: id)
    post.content = .value(content)
    post.translation = .value(translation)
    post.translatable = .value(translatable)
    var card = PostCard(
      kind: .summaryLargeImage, url: try #require(URL(string: "https://example.invalid/page")),
      title: "A walk beside the water", summary: "A quiet afternoon.",
      image: PostCard.Image(
        url: try #require(URL(string: "https://example.invalid/image.jpg")), width: 1200,
        height: 600, alt: "Trees reflected in the water"))
    if pollChoices > 0 {
      card = PostCard(
        kind: .poll, url: try #require(URL(string: "https://example.invalid/poll")),
        poll: PostPoll(
          id: "card://synthetic-poll",
          choices: (1...pollChoices).map {
            .init(
              id: "choice\($0)", label: "Option \($0)", votes: 0,
              image: choiceImages
                ? PostCard.Image(
                  url: URL(string: "https://example.invalid/choice\($0).jpg")!, width: 420,
                  height: 420, alt: nil) : nil)
          },
          endsAt: instant, durationMinutes: 5, countsAreFinal: true,
          name: choiceImages ? "1906814671912599552:poll_choice_images" : nil))
    }
    post.card = .value(card)
    var delta = EntityDelta()
    delta.posts = [post]
    let entry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "translated-row"), sortIndex: "opaque",
      content: .item(.post(.present(id), repost: nil)))
    try await source.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(query: query, direction: .refresh, instructions: [.add([entry])]),
        issues: []), ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation), now: instant)
    let cache = try TimelineFileCache(root: root, policy: policy)
    try await cache.write(
      source.archive(binding), ticket: cache.prepareWrite(query: query, owner: owner), now: instant)
    await cache.close()
    let reopened = try TimelineFileCache(root: root, policy: policy)
    let saved = try hit(await reopened.read(query: query, owner: owner, now: instant))
    let restored = TimelineStore()
    let home = try await restored.bind(slotID: UUID(), query: query, account: owner)
    try await restored.replay(saved, ticket: restored.beginReplay(home))
    let detailStore = TimelineStore()
    let detail = try await detailStore.bind(
      slotID: UUID(), query: QueryIdentity(account: owner.id, timeline: .post, owner: id.postID),
      account: owner)
    #expect(try await detailStore.seedEntityPage(detail, archive: saved))
    for record in [
      try await restored.snapshot(home).posts[id]?.post,
      try await detailStore.snapshot(detail).posts[id]?.post,
    ] {
      #expect(record?.content == content)
      #expect(record?.translation == translation)
      #expect(record?.translatable == translatable)
      #expect(record?.card == card)
    }
  }

  @Test(arguments: [1, 2, 3, 4, 5, 6, 7, 8, 9])
  func previousFormatRequiresFreshReadWithoutChangingTheFile(previousFormat: Int)
    async throws
  {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root, policy: policy)
    let value = try await archive()
    try await cache.write(
      value, ticket: cache.prepareWrite(query: query, owner: owner), now: instant)
    let path = try await cache.location(query)
    var old = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
    #expect(old["formatVersion"] as? Int == 10)
    old["formatVersion"] = previousFormat
    try RoostCacheDatabase.executeSQL(
      root: root, "UPDATE timeline_page SET format_version = \(previousFormat);")
    await cache.close()
    let reopened = try TimelineFileCache(root: root, policy: policy)
    guard
      case .miss(.incompatible) = try await reopened.read(query: query, owner: owner, now: instant)
    else {
      Issue.record("An older format requires a new read")
      return
    }
    try await reopened.write(
      value, ticket: reopened.prepareWrite(query: query, owner: owner), now: instant)
    #expect(try hit(await reopened.read(query: query, owner: owner, now: instant)) == value)
  }

  @Test func test_STORAGE_07_halfWriteKeepsPreviousSnapshotAndRestartReadsIt() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root, policy: policy)
    let previous = try await archive()
    let ticket = try await cache.prepareWrite(query: query, owner: owner)
    try await cache.write(previous, ticket: ticket, now: instant)
    let queryPath = try await cache.location(query)
    await cache.close()
    let failing = try TimelineFileCache(
      root: root, policy: policy,
      writer: AtomicCacheFile { data, url in
        try Data(data.prefix(data.count / 2)).write(to: url)
        throw TestFailure.halfWrite
      })
    let failedTicket = try await failing.prepareWrite(query: query, owner: owner)
    let next = try await archive(text: "new")
    await #expect(throws: TestFailure.self) {
      try await failing.write(next, ticket: failedTicket, now: instant)
    }
    await failing.close()
    let reopened = try TimelineFileCache(root: root, policy: policy)
    #expect(try hit(await reopened.read(query: query, owner: owner, now: instant)) == previous)
    let files = try FileManager.default.contentsOfDirectory(
      at: queryPath.deletingLastPathComponent(), includingPropertiesForKeys: nil)
    #expect(Set(files.map(\.lastPathComponent)) == [queryPath.lastPathComponent])
    let replacement = try await reopened.prepareWrite(query: query, owner: owner)
    try await reopened.write(next, ticket: replacement, now: instant)
    await reopened.close()
    let secondRestart = try TimelineFileCache(root: root, policy: policy)
    #expect(try hit(await secondRestart.read(query: query, owner: owner, now: instant)) == next)
  }

  @Test func test_STORAGE_04_06_TIMELINE_06_diskNamespacesUseCapturedAccountAndFullQuery()
    async throws
  {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root, policy: policy)
    let second = AccountRef(id: AccountID(userID: "fixture-b"), sessionGeneration: 1)
    let variants = [
      query, QueryIdentity(account: owner.id, timeline: .home, sort: "hot"),
      QueryIdentity(
        account: owner.id, timeline: .home, child: "media", filter: "images", topic: "topic"),
      QueryIdentity(account: second.id, timeline: .home),
      QueryIdentity(account: owner.id, timeline: .post, owner: "SYNTHETIC", sort: "latest"),
      QueryIdentity(account: owner.id, timeline: .post, owner: "SYNTHETIC", sort: "recent"),
      QueryIdentity(account: owner.id, timeline: .post, owner: "SYNTHETIC", sort: "likes"),
      QueryIdentity(account: owner.id, timeline: .home, excludedTopicIDs: ["SYNTHETIC-A"]),
      QueryIdentity(account: owner.id, timeline: .home, excludedTopicIDs: ["SYNTHETIC-B"]),
      QueryIdentity(
        account: owner.id, timeline: .home, excludedTopicIDs: ["SYNTHETIC-A", "SYNTHETIC-B"]),
    ]
    let lateA = try await cache.prepareWrite(query: query, owner: owner)
    for (index, variant) in variants.enumerated() where index > 0 {
      let account = AccountRef(id: variant.account, sessionGeneration: 1)
      let write = try await cache.prepareWrite(query: variant, owner: account)
      try await cache.write(
        archive(query: variant, text: String(index)), ticket: write, now: instant)
    }
    // B has written its foreground snapshot; late A still writes only A's path.
    try await cache.write(archive(text: "late-a"), ticket: lateA, now: instant)
    await cache.close()
    let reopened = try TimelineFileCache(root: root, policy: policy)
    for (index, variant) in variants.enumerated() {
      let account = AccountRef(id: variant.account, sessionGeneration: 1)
      let value = try hit(await reopened.read(query: variant, owner: account, now: instant))
      #expect(value.cursors[.bottom]?.token == (index == 0 ? "late-a" : String(index)))
    }
    await #expect(throws: TimelineCacheError.self) {
      try await reopened.read(query: query, owner: second)
    }
  }

  @Test func supersededWriteAndRemovedAccountCannotOverwriteNewSnapshot() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root, policy: policy)
    let old = try await cache.prepareWrite(query: query, owner: owner)
    let latest = try await cache.prepareWrite(query: query, owner: owner)
    let value = try await archive(text: "latest")
    try await cache.write(value, ticket: latest, now: instant)
    await #expect(throws: TimelineCacheError.self) {
      try await cache.write(value, ticket: old, now: instant)
    }
    let pending = try await cache.prepareWrite(query: query, owner: owner)
    await cache.synchronizeAccount(AccountRef(id: owner.id, sessionGeneration: 2))
    await #expect(throws: TimelineCacheError.self) {
      try await cache.write(value, ticket: pending, now: instant)
    }
    let current = AccountRef(id: owner.id, sessionGeneration: 2)
    #expect(try hit(await cache.read(query: query, owner: current, now: instant)) == value)
  }

  @Test func corruptUnknownVersionOversizedAndSymlinkFilesAreCacheMisses() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root, policy: policy)
    let seed = try await archive()
    try await cache.write(
      seed, ticket: cache.prepareWrite(query: query, owner: owner), now: instant)
    let path = try await cache.location(query)
    func sql(_ stmt: String) throws {
      try RoostCacheDatabase.executeSQL(root: root, stmt)
    }
    // 1. Corrupt body bytes -> .corrupt (and row is removed on miss).
    try Data("broken".utf8).write(to: path)
    await cache.close()
    let reopened0 = try TimelineFileCache(root: root, policy: policy)
    if case .miss(let r1) = try await reopened0.read(query: query, owner: owner) {
      #expect(r1 == .corrupt)
    } else {
      Issue.record("Expected .corrupt miss")
    }
    // 2. Incompatible format_version -> .incompatible.
    try await reopened0.write(
      seed, ticket: reopened0.prepareWrite(query: query, owner: owner), now: instant)
    try sql("UPDATE timeline_page SET format_version = 999;")
    await reopened0.close()
    let reopened1 = try TimelineFileCache(root: root, policy: policy)
    if case .miss(let r2) = try await reopened1.read(query: query, owner: owner) {
      #expect(r2 == .incompatible)
    } else {
      Issue.record("Expected .incompatible miss")
    }
    // 3. Oversized byte_count -> .oversized.
    try await reopened1.write(
      seed, ticket: reopened1.prepareWrite(query: query, owner: owner), now: instant)
    try sql("UPDATE timeline_page SET byte_count = \(policy.maximumEntryBytes + 1);")
    await reopened1.close()
    let reopened2 = try TimelineFileCache(root: root, policy: policy)
    if case .miss(let r3) = try await reopened2.read(query: query, owner: owner) {
      #expect(r3 == .oversized)
    } else {
      Issue.record("Expected .oversized miss")
    }
    // 4. Symlink body -> .unreadable without touching target.
    try await reopened2.write(
      seed, ticket: reopened2.prepareWrite(query: query, owner: owner), now: instant)
    let path2 = try await reopened2.location(query)
    try FileManager.default.removeItem(at: path2)
    let external = root.appendingPathComponent("draft-record")
    try Data("user content".utf8).write(to: external)
    try FileManager.default.createSymbolicLink(at: path2, withDestinationURL: external)
    await reopened2.close()
    let reopened3 = try TimelineFileCache(root: root, policy: policy)
    guard case .miss(.unreadable) = try await reopened3.read(query: query, owner: owner) else {
      Issue.record("Symbolic links must not be followed")
      return
    }
    #expect(try Data(contentsOf: external) == Data("user content".utf8))
    await reopened3.close()
  }

  @Test func test_STORAGE_02_08_retentionFreshnessAndCleanupDoNotDeleteUserData() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root, policy: policy)
    let value = try await archive()
    let ticket = try await cache.prepareWrite(query: query, owner: owner)
    try await cache.write(value, ticket: ticket, now: instant)
    let draft = root.appendingPathComponent("drafts")
    let credential = root.appendingPathComponent("credential-reference")
    try Data("draft".utf8).write(to: draft)
    try Data("reference only".utf8).write(to: credential)
    guard case .hit(_, .fresh) = try await cache.read(query: query, owner: owner, now: instant)
    else {
      Issue.record("Expected fresh hit")
      return
    }
    guard
      case .hit(_, .stale) = try await cache.read(
        query: query, owner: owner, now: instant.addingTimeInterval(101))
    else {
      Issue.record("Read does not apply retention cleanup")
      return
    }
    let cleanup = try await cache.cleanup(now: instant.addingTimeInterval(101))
    #expect(cleanup.removedFiles == 1)
    #expect(try await cache.cleanup(now: instant.addingTimeInterval(102)).skipped)
    guard case .miss(.absent) = try await cache.read(query: query, owner: owner) else {
      Issue.record("Cleanup must invalidate memory")
      return
    }
    try await cache.clear(account: owner.id)
    #expect(try Data(contentsOf: draft) == Data("draft".utf8))
    #expect(try Data(contentsOf: credential) == Data("reference only".utf8))
  }

  @Test func byteBudgetEvictsOldestWritesAndAccountClearPreservesOtherPartition() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root, policy: policy)
    let first = try await archive()
    try await cache.write(
      first, ticket: cache.prepareWrite(query: query, owner: owner), now: instant)
    let secondQuery = QueryIdentity(account: owner.id, timeline: .bookmarks)
    let second = try await archive(query: secondQuery)
    try await cache.write(
      second, ticket: cache.prepareWrite(query: secondQuery, owner: owner),
      now: instant.addingTimeInterval(1))
    let newerPath = try await cache.location(secondQuery)
    let newerBytes = try Data(contentsOf: newerPath).count
    let small = TimelineCachePolicy(
      readFreshness: 10, retention: 100, cleanupInterval: 0,
      byteCapacity: newerBytes + 1,
      maximumEntryBytes: 50_000, memoryEntries: 1)
    await cache.close()
    let limited = try TimelineFileCache(root: root, policy: small)
    let trimmed = try await limited.cleanup(now: instant.addingTimeInterval(2))
    #expect(trimmed.removedFiles == 1)
    #expect(trimmed.remainingBytes == newerBytes)
    await limited.close()
    let reopened = try TimelineFileCache(root: root, policy: policy)
    let b = AccountRef(id: AccountID(userID: "fixture-b"), sessionGeneration: 1)
    let bQuery = QueryIdentity(account: b.id, timeline: .home)
    try await reopened.write(
      archive(query: bQuery), ticket: reopened.prepareWrite(query: bQuery, owner: b), now: instant)
    try await reopened.clear(account: owner.id)
    #expect(try hit(await reopened.read(query: bQuery, owner: b, now: instant)).query == bQuery)
  }

  @Test func clearingOneAccountKeepsOtherAccountsResidentPages() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root, policy: policy)
    let b = AccountRef(id: AccountID(userID: "fixture-b"), sessionGeneration: 1)
    let bQuery = QueryIdentity(account: b.id, timeline: .home)
    try await cache.write(
      archive(), ticket: cache.prepareWrite(query: query, owner: owner), now: instant)
    try await cache.write(
      archive(query: bQuery), ticket: cache.prepareWrite(query: bQuery, owner: b), now: instant)
    // Without its file, account B's page can only come from memory.
    try FileManager.default.removeItem(at: try await cache.location(bQuery))
    try await cache.clear(account: owner.id)
    #expect(try hit(await cache.read(query: bQuery, owner: b, now: instant)).query == bQuery)
    guard case .miss(.absent) = try await cache.read(query: query, owner: owner, now: instant)
    else {
      Issue.record("The cleared account's resident page survived")
      return
    }
    try await cache.retainAccounts([owner.id])
    guard case .miss(.absent) = try await cache.read(query: bQuery, owner: b, now: instant) else {
      Issue.record("A removed account's resident page survived retention")
      return
    }
  }

  @Test func test_STORAGE_13_smallMemoryLRUEvictsByReadRecencyAndEntryCount() {
    var cache = LRUCache<String, Int>(capacity: 2)
    cache.insert(1, for: "A")
    cache.insert(2, for: "B")
    #expect(cache.value(for: "A") == 1)
    cache.insert(3, for: "C")
    #expect(cache.value(for: "B") == nil)
    #expect(cache.value(for: "A") == 1)
    #expect(cache.value(for: "C") == 3)
    cache.insert(4, for: "A")
    #expect(cache.count == 2)
    #expect(cache.value(for: "A") == 4)
    var disabled = LRUCache<String, Int>(capacity: 0)
    disabled.insert(1, for: "key")
    #expect(disabled.count == 0)
  }
}
