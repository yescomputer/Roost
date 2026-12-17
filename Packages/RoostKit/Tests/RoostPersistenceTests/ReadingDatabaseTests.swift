import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostPersistence

@Suite("Reading SQLite database (P2-a)")
struct ReadingDatabaseTests {
  private let now = Date(timeIntervalSince1970: 1_800_000_000)

  private func makeRoot(_ tag: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-reading-\(tag)-\(UUID().uuidString)", isDirectory: true)
  }

  private func runSQLite(_ dbPath: String, _ sql: String) throws {
    try RoostCacheDatabase.executeSQLFile(at: URL(fileURLWithPath: dbPath), sql)
  }

  private func event(_ post: String, owner: AccountRef, at date: Date) -> SeenObservation {
    SeenObservation(
      owner: owner,
      occurrence: OccurrenceIdentity(
        entry: EntryIdentity(
          query: QueryIdentity(account: owner.id, timeline: .home), entryID: "e-\(post)"),
        post: PostIdentity(postID: post), sortIndex: "1"),
      observedAt: date)
  }

  private func fileContains(_ url: URL, needle: String) -> Bool {
    guard let data = try? Data(contentsOf: url) else { return false }
    return data.range(of: Data(needle.utf8)) != nil
  }

  @Test func normalizedSearchHandlesCJKDiacriticsWildcardsAndStatusErasure() async throws {
    let db = try await PersistenceActor.open(inMemory: true)
    let seen = try SeenStore(persistence: db)
    let history = seen.readingHistory
    let owner = AccountRef(id: AccountID(userID: "search-u"), sessionGeneration: 1)
    let ticket = try #require(try await history.ticket(owner: owner, startedAt: now.addingTimeInterval(-10)))

    let samples: [(String, String, String?, String?)] = [
      ("cjk", "今天天气真好，适合散步", "梧桐", "wutong"),
      ("diac", "Cafe\u{301} e\u{301}lan morning", "Noël", "noel"),
      ("wild", "100% pure_match value", "Tester", "test_user"),
      ("width", "Ｈｅｌｌｏ　World", nil, nil),
      ("del", "Secret deleted message", nil, nil),
    ]
    let batch = samples.enumerated().map { idx, item in
      SeenHistoryObservation(
        event: event(item.0, owner: owner, at: now.addingTimeInterval(Double(idx))),
        content: ReadingHistoryContent(
          text: item.1, authorName: item.2, authorHandle: item.3, kinds: [.text]),
        ticket: ticket)
    }
    _ = try await seen.observe(batch)

    func search(_ q: String, limit: Int = 50) async throws -> [String] {
      try await history.read(owner: owner, query: ReadingHistoryQuery(text: q), limit: limit, now: now)
        .entries.map(\.id.postID)
    }

    // 1- and 2-char CJK terms (FTS5 trigram would return 0).
    #expect(try await search("天") == ["cjk"])
    #expect(try await search("天气") == ["cjk"])
    #expect(try await search("梧桐") == ["cjk"])

    // Case + diacritic + decomposed/precomposed Unicode folding.
    #expect(try await search("café") == ["diac"])
    #expect(try await search("CAFE") == ["diac"])
    #expect(try await search("élan") == ["diac"])
    #expect(try await search("noel") == ["diac"])

    // `%` and `_` are literal characters, never SQL wildcards.
    #expect(try await search("%") == ["wild"])
    #expect(try await search("100%") == ["wild"])
    #expect(try await search("pure_match") == ["wild"])
    #expect(try await search("100x").isEmpty)

    // Fullwidth folding.
    #expect(try await search("hello") == ["width"])

    // Pagination.
    let p1 = try await history.read(owner: owner, limit: 2, now: now)
    #expect(p1.entries.count == 2 && p1.next != nil)
    let p2 = try await history.read(owner: owner, cursor: p1.next, limit: 2, now: now)
    #expect(p2.entries.count == 2 && p2.next != nil)
    let p3 = try await history.read(owner: owner, cursor: p2.next, limit: 2, now: now)
    #expect(p3.entries.count == 1 && p3.next == nil)

    // Status erasure removes searchable text.
    try await history.updateStatuses([PostIdentity(postID: "del"): .deleted], owner: owner)
    #expect(try await search("Secret").isEmpty)
  }

  @Test func deletionAndStatusErasurePurgePlaintextFromMainDBAndWALAndKeepBackupScope()
    async throws
  {
    let root = makeRoot("purge")
    defer {
      RoostReadingDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let storeURL = root.appendingPathComponent("roost.store")
    let db = try await PersistenceActor.open(url: storeURL)
    let seen = try SeenStore(persistence: db)
    let history = seen.readingHistory
    let owner = AccountRef(id: AccountID(userID: "purge-u"), sessionGeneration: 1)
    let ticket = try #require(try await history.ticket(owner: owner, startedAt: now.addingTimeInterval(-10)))

    let secret1 = "TOP_SECRET_SINGLE_DELETE_TOKEN_9911"
    let secret2 = "TOP_SECRET_CLEAR_ALL_TOKEN_8822"
    _ = try await seen.observe([
      SeenHistoryObservation(
        event: event("s1", owner: owner, at: now),
        content: ReadingHistoryContent(text: secret1, authorName: nil, authorHandle: nil, kinds: [.text]),
        ticket: ticket),
      SeenHistoryObservation(
        event: event("s2", owner: owner, at: now.addingTimeInterval(1)),
        content: ReadingHistoryContent(text: secret2, authorName: nil, authorHandle: nil, kinds: [.text]),
        ticket: ticket),
    ])

    let readingURL = root.appendingPathComponent(RoostReadingDatabase.fileName)
    let walURL = URL(fileURLWithPath: readingURL.path + "-wal")
    // D23: backup scope stays unchanged (not excluded from backup).
    let excluded = try readingURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
    #expect(excluded != true)

    // Single delete purges plaintext from main DB + WAL via checkpointTruncate.
    try await history.delete(PostIdentity(postID: "s1"), owner: owner, now: now.addingTimeInterval(2))
    #expect(!fileContains(readingURL, needle: secret1))
    #expect(!fileContains(walURL, needle: secret1))

    // Clear all purges remaining plaintext from main DB + WAL.
    try await history.delete(nil, owner: owner, now: now.addingTimeInterval(3))
    #expect(!fileContains(readingURL, needle: secret2))
    #expect(!fileContains(walURL, needle: secret2))
  }

  @Test func corruptReadingDatabaseIsPreservedAndNeverAutoRebuilt() async throws {
    let root = makeRoot("corrupt")
    defer {
      RoostReadingDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let readingURL = root.appendingPathComponent(RoostReadingDatabase.fileName)
    let corruptBytes = Data("CORRUPT_USER_HISTORY_DO_NOT_DELETE".utf8)
    try corruptBytes.write(to: readingURL)

    let db = try await PersistenceActor.open(url: root.appendingPathComponent("roost.store"))
    let seen = try SeenStore(persistence: db)
    let owner = AccountRef(id: AccountID(userID: "c-u"), sessionGeneration: 1)
    await #expect(throws: (any Error).self) {
      _ = try await seen.snapshot(owner: owner)
    }
    #expect(try Data(contentsOf: readingURL) == corruptBytes)
  }

  @Test func interruptedLegacySwiftDataMigrationRollsBackAndRetriesCleanly() async throws {
    let root = makeRoot("migrate")
    defer {
      RoostReadingDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let storeURL = root.appendingPathComponent("roost.store")
    let owner = AccountRef(id: AccountID(userID: "mig-u"), sessionGeneration: 1)
    let post = PostIdentity(postID: "mig-post-1")
    let postHex = try JSONEncoder().encode(post).map { String($0, radix: 16).count == 1 ? "0" + String($0, radix: 16) : String($0, radix: 16) }.joined()
    let occ = OccurrenceIdentity(
      entry: EntryIdentity(
        query: QueryIdentity(account: owner.id, timeline: .home), entryID: "e-mig"),
      post: post, sortIndex: "1")
    let occKey = try Data.sortedJSON(occ).sha256Hex
    let occHex = try JSONEncoder().encode(occ).map { String($0, radix: 16).count == 1 ? "0" + String($0, radix: 16) : String($0, radix: 16) }.joined()
    let content = ReadingHistoryContent(text: "Migrated 天气 Café", authorName: "A", authorHandle: "a", kinds: [.text])
    let contentHex = try JSONEncoder().encode(content).map { String($0, radix: 16).count == 1 ? "0" + String($0, radix: 16) : String($0, radix: 16) }.joined()
    let cdNow = now.timeIntervalSinceReferenceDate
    let uuidHex = "00112233445566778899AABBCCDDEEFF"

    try runSQLite(
      storeURL.path,
      """
      CREATE TABLE ZSEENSEQUENCERECORD (Z_PK INTEGER PRIMARY KEY, ZVALUE INTEGER, ZLASTCLEANUP TIMESTAMP, ZACCOUNTKEY VARCHAR);
      CREATE TABLE ZSEENRECORD (Z_PK INTEGER PRIMARY KEY, ZEXPOSURES INTEGER, ZOBSERVATIONORDER INTEGER, ZLASTOBSERVEDAT TIMESTAMP, ZACCOUNTKEY VARCHAR, ZKEY VARCHAR, ZPOSTKEY VARCHAR, ZOCCURRENCEDATA BLOB);
      CREATE TABLE ZSEENEVENTRECORD (Z_PK INTEGER PRIMARY KEY, ZOBSERVATIONORDER INTEGER, ZOBSERVEDAT TIMESTAMP, ZACCOUNTKEY VARCHAR, ZOCCURRENCEKEY VARCHAR, ZEVENTID BLOB);
      CREATE TABLE ZREADINGHISTORYRECORD (Z_PK INTEGER PRIMARY KEY, ZOBSERVATIONORDER INTEGER, ZOBSERVEDAT TIMESTAMP, ZACCOUNTKEY VARCHAR, ZKINDS VARCHAR, ZPOSTKEY VARCHAR, ZSEARCHTEXT VARCHAR, ZSTATUS VARCHAR, ZCONTENT BLOB, ZIDENTITY BLOB);
      CREATE TABLE ZREADINGHISTORYPOLICYRECORD (Z_PK INTEGER PRIMARY KEY, ZRETENTIONDAYS INTEGER, ZCHANGEDAT TIMESTAMP, ZACCOUNTKEY VARCHAR, ZREVISION BLOB);
      INSERT INTO ZSEENSEQUENCERECORD VALUES (1, 7, NULL, '\(owner.id.storageKey)');
      INSERT INTO ZSEENRECORD VALUES (1, 3, 7, \(cdNow), '\(owner.id.storageKey)', '\(occKey)', 'x:mig-post-1', X'\(occHex)');
      INSERT INTO ZSEENEVENTRECORD VALUES (1, 7, \(cdNow), '\(owner.id.storageKey)', '\(occKey)', X'\(uuidHex)');
      INSERT INTO ZREADINGHISTORYRECORD VALUES (1, 7, \(cdNow), '\(owner.id.storageKey)', '|text|', 'x:mig-post-1', 'Migrated 天气 Café', 'saved', X'\(contentHex)', X'\(postHex)');
      INSERT INTO ZREADINGHISTORYPOLICYRECORD VALUES (1, 30, \(cdNow - 100), '\(owner.id.storageKey)', X'\(uuidHex)');
      """)

    enum SimCrash: Error { case boom }
    #expect(throws: SimCrash.self) {
      try RoostReadingDatabase.migrateLegacySwiftDataIfNeeded(storeURL: storeURL) {
        throw SimCrash.boom
      }
    }
    // Transaction rolled back -> zero rows persisted in reading DB.
    let midDB = try #require(try RoostReadingDatabase.existing(root: root))
    #expect(try midDB.fetchInt("SELECT COUNT(*) FROM reading_history") == 0)

    // Retry succeeds atomically with zero lost or duplicated rows.
    try RoostReadingDatabase.migrateLegacySwiftDataIfNeeded(storeURL: storeURL)
    let afterDB = try #require(try RoostReadingDatabase.existing(root: root))
    #expect(try afterDB.fetchInt("SELECT int_value FROM reading_meta WHERE key = 'migrated_from_swiftdata'") == 1)

    // Re-running is a no-op.
    try RoostReadingDatabase.migrateLegacySwiftDataIfNeeded(storeURL: storeURL)
    #expect(try afterDB.fetchInt("SELECT COUNT(*) FROM reading_history") == 1)
    #expect(try afterDB.fetchInt("SELECT COUNT(*) FROM seen_occurrence") == 1)
    #expect(try afterDB.fetchInt("SELECT retention_days FROM reading_history_policy") == 30)
  }

  @Test func fenceBlocksDuringRemovalAndAllowsReloginAtGenerationOne() async throws {
    let root = makeRoot("fence")
    defer {
      RoostReadingDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let db = try await PersistenceActor.open(url: root.appendingPathComponent("roost.store"))
    let seen = try SeenStore(persistence: db)
    let gen1 = AccountRef(id: AccountID(userID: "fence-u"), sessionGeneration: 1)
    _ = try await seen.observe(event("p1", owner: gen1, at: now))

    try await db.removeReadingData(account: gen1.id, retiredGeneration: 1)
    await #expect(throws: SeenError.superseded) {
      _ = try await seen.observe(event("p2", owner: gen1, at: now))
    }
    await db.clearReadingFence(account: gen1.id, installedGeneration: 1)
    let receipt = try await seen.observe(event("p3", owner: gen1, at: now))
    #expect(receipt.observationOrder == 1)
  }

  @Test func tenThousandRowCapAndSearchLatency() async throws {
    let root = makeRoot("perf")
    defer {
      RoostReadingDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let db = try await PersistenceActor.open(url: root.appendingPathComponent("roost.store"))
    let seen = try SeenStore(
      persistence: db,
      policy: SeenPolicy(
        retention: 90 * 86_400, cleanupInterval: 86_400,
        maximumOccurrences: 20_000, maximumEvents: 20_000))
    let history = seen.readingHistory
    let owner = AccountRef(id: AccountID(userID: "perf-u"), sessionGeneration: 1)
    let ticket = try #require(try await history.ticket(owner: owner, startedAt: now.addingTimeInterval(-10)))

    // Insert 10,005 rows in batches of 250 -> cap at 10,000, evicting oldest 5.
    for start in stride(from: 0, to: 10_005, by: 250) {
      let end = min(start + 250, 10_005)
      let batch = (start..<end).map { i in
        SeenHistoryObservation(
          event: event("p-\(i)", owner: owner, at: now.addingTimeInterval(Double(i))),
          content: ReadingHistoryContent(
            text: i == 9_999 ? "needle 天气 target" : "regular post number \(i) body",
            authorName: "User \(i % 100)", authorHandle: "user_\(i % 100)", kinds: [.text]),
          ticket: ticket)
      }
      _ = try await seen.observe(batch)
    }

    let firstPage = try await history.read(owner: owner, limit: 1, now: now.addingTimeInterval(20_000))
    #expect(firstPage.entries.first?.id.postID == "p-10004")
    let evicted = try await history.entries([PostIdentity(postID: "p-0")], owner: owner, now: now.addingTimeInterval(20_000))
    #expect(evicted.isEmpty)

    // Measure 20 miss/hit queries over 10,000 rows (even in Debug, SQLite instr() is a few ms).
    let clock = ContinuousClock()
    var hitCount = 0
    let elapsed = try await clock.measure {
      for _ in 0..<20 {
        let res = try await history.read(
          owner: owner, query: ReadingHistoryQuery(text: "天气"), limit: 20,
          now: now.addingTimeInterval(20_000))
        hitCount = res.entries.count
      }
    }
    #expect(hitCount == 1)
    let avgMs = Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
    #expect(avgMs / 20.0 < 100.0)
  }
}
