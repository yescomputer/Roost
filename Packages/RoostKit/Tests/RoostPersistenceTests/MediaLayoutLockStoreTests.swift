import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import Testing

struct MediaLayoutLockStoreTests {
  private let first = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)
  private let second = AccountRef(id: AccountID(userID: "100002"), sessionGeneration: 1)

  @Test func persistsAspectRatiosAcrossInstancesSeparatesAccountsAndRejectsInvalidSizes()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let store = MediaLayoutLockStore(root: root, capacityPerScope: 16)
    let key = "https://pbs.twimg.com/media/dimensionless_sample.jpg"
    let ratio = try await store.record(width: 1600, height: 1000, for: key, owner: first)
    #expect(ratio == 1.6)
    #expect(await store.aspectRatio(for: key, account: first.id) == 1.6)
    #expect(await store.aspectRatio(for: key, account: second.id) == nil)
    #expect(try await store.storedBytes() > 0)

    // Invalid or zero dimensions never overwrite valid locked dimensions.
    #expect(try await store.record(width: 0, height: 400, for: key, owner: first) == nil)
    #expect(try await store.record(width: 70_000, height: 400, for: key, owner: first) == nil)

    // Reopening from disk preserves the locked ratio by SHA-256 resource digest.
    let reopened = MediaLayoutLockStore(root: root, capacityPerScope: 16)
    #expect(await reopened.aspectRatio(for: key, account: first.id) == 1.6)
    let snapshot = await reopened.snapshot(account: first.id)
    #expect(snapshot[MediaLayoutLockStore.digest(for: key)] == 1.6)

    // Account retention removes deleted accounts without touching surviving accounts.
    _ = try await reopened.record(width: 900, height: 1200, for: key, owner: second)
    #expect(await reopened.aspectRatio(for: key, account: second.id) == 0.75)
    try await reopened.retainAccounts([first.id])
    #expect(await reopened.aspectRatio(for: key, account: first.id) == 1.6)
    #expect(await reopened.aspectRatio(for: key, account: second.id) == nil)

    try await reopened.clear(account: first.id)
    #expect(await reopened.aspectRatio(for: key, account: first.id) == nil)
  }

  @Test func recordsCoalesceIntoOneLaterWriteAndAClearDropsUnwrittenRatios() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MediaLayoutLockStore(root: root, capacityPerScope: 16, flushDelay: .seconds(3_600))
    let dbURL = root.appendingPathComponent("roost-cache.sqlite", isDirectory: false)
    for index in 0..<5 {
      _ = try await store.record(width: 100 + index, height: 100, for: "key-\(index)", owner: first)
    }
    #expect(await store.aspectRatio(for: "key-4", account: first.id) == 1.04)
    // Nothing is on disk until the coalesced flush.
    #expect(!FileManager.default.fileExists(atPath: dbURL.path))
    await store.flush()
    #expect(FileManager.default.fileExists(atPath: dbURL.path))
    let reopened = MediaLayoutLockStore(root: root, capacityPerScope: 16)
    #expect(await reopened.snapshot(account: first.id).count == 5)

    // A clear before the flush leaves nothing to resurrect the cleared ratios.
    _ = try await store.record(width: 300, height: 100, for: "late", owner: second)
    try await store.clear(account: second.id)
    await store.flush()
    let cold = MediaLayoutLockStore(root: root, capacityPerScope: 16)
    #expect(await cold.aspectRatio(for: "late", account: second.id) == nil)

    // The delayed write happens on its own while the store lives.
    let timed = MediaLayoutLockStore(root: root, capacityPerScope: 16, flushDelay: .milliseconds(1))
    _ = try await timed.record(width: 200, height: 100, for: "timed", owner: second)
    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
    while ContinuousClock.now < deadline,
      await MediaLayoutLockStore(root: root).aspectRatio(for: "timed", account: second.id) == nil
    {
      await Task.yield()
    }
    #expect(
      await MediaLayoutLockStore(root: root).aspectRatio(for: "timed", account: second.id) == 2)
    #expect(await timed.aspectRatio(for: "timed", account: second.id) == 2)
  }

  @Test func evictsOldestTimestampHandlesOutOfOrderAndSkipsNoOpRewrites() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let store = MediaLayoutLockStore(root: root, capacityPerScope: 16, flushDelay: .seconds(3_600))
    let base = Date(timeIntervalSince1970: 1_760_000_000)

    // Fill to capacity with an out-of-order older timestamp recorded mid-stream.
    for index in 0..<16 {
      let timestamp =
        index == 7
        ? base.addingTimeInterval(-100)
        : base.addingTimeInterval(TimeInterval(index))
      _ = try await store.record(
        width: 100 + index, height: 100, for: "item-\(index)", owner: first, now: timestamp)
    }
    #expect(await store.snapshot(account: first.id).count == 16)

    // Recording a 17th entry evicts the oldest timestamp (`item-7`), not insertion order (`item-0`).
    _ = try await store.record(
      width: 200, height: 100, for: "item-new", owner: first, now: base.addingTimeInterval(20))
    #expect(await store.snapshot(account: first.id).count == 16)
    #expect(await store.aspectRatio(for: "item-7", account: first.id) == nil)
    #expect(await store.aspectRatio(for: "item-0", account: first.id) == 1.0)
    #expect(await store.aspectRatio(for: "item-new", account: first.id) == 2.0)

    // Flush, then remove the scope rows from SQLite while memory stays warm so any unnecessary
    // rewrite is visible on a fresh reader.
    await store.flush()
    let freshBeforeNoOp = MediaLayoutLockStore(root: root, capacityPerScope: 16)
    #expect(await freshBeforeNoOp.snapshot(account: first.id).count == 16)
    try await freshBeforeNoOp.clear(account: first.id)
    #expect(await MediaLayoutLockStore(root: root, capacityPerScope: 16).snapshot(account: first.id).isEmpty)

    // Duplicate width/height neither marks dirty nor refreshes `updatedAt`.
    let dupRatio = try await store.record(
      width: 100, height: 100, for: "item-0", owner: first, now: base.addingTimeInterval(500))
    #expect(dupRatio == 1.0)
    await store.flush()
    #expect(await MediaLayoutLockStore(root: root, capacityPerScope: 16).snapshot(account: first.id).isEmpty)

    // A brand-new entry older than every cached entry is evicted immediately without displacing
    // newer entries or rewriting disk.
    let staleRatio = try await store.record(
      width: 400, height: 100, for: "item-stale", owner: first, now: base.addingTimeInterval(-50))
    #expect(staleRatio == 4.0)
    #expect(await store.aspectRatio(for: "item-stale", account: first.id) == nil)
    #expect(await store.aspectRatio(for: "item-0", account: first.id) == 1.0)
    await store.flush()
    #expect(await MediaLayoutLockStore(root: root, capacityPerScope: 16).snapshot(account: first.id).isEmpty)

    // Updating an existing entry's dimensions refreshes its timestamp so it survives the next
    // eviction, while `item-0` (whose duplicate write did not refresh its timestamp) is evicted.
    _ = try await store.record(
      width: 300, height: 100, for: "item-1", owner: first, now: base.addingTimeInterval(600))
    _ = try await store.record(
      width: 500, height: 100, for: "item-overflow", owner: first,
      now: base.addingTimeInterval(601))
    #expect(await store.aspectRatio(for: "item-0", account: first.id) == nil)
    #expect(await store.aspectRatio(for: "item-1", account: first.id) == 3.0)
    #expect(await store.aspectRatio(for: "item-overflow", account: first.id) == 5.0)
    await store.flush()
    let reopened = MediaLayoutLockStore(root: root, capacityPerScope: 16)
    #expect(await reopened.snapshot(account: first.id).count == 16)
    #expect(await reopened.aspectRatio(for: "item-0", account: first.id) == nil)
    #expect(await reopened.aspectRatio(for: "item-1", account: first.id) == 3.0)
    #expect(await reopened.aspectRatio(for: "item-overflow", account: first.id) == 5.0)
  }

  @Test func breaksEqualTimestampTiesDeterministicallyByDigest() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let store = MediaLayoutLockStore(root: root, capacityPerScope: 16, flushDelay: .seconds(3_600))
    let sameTime = Date(timeIntervalSince1970: 1_760_000_000)
    let keys = (0..<18).map { "tie-\($0)" }
    let byDigest = keys.sorted {
      MediaLayoutLockStore.digest(for: $0) < MediaLayoutLockStore.digest(for: $1)
    }

    // Seed 16 entries including the smallest digest, then overflow once by evicting the existing
    // smallest digest (`byDigest[0]`) and once by self-evicting a new smaller digest (`byDigest[1]`).
    let insertionOrder = [byDigest[0]] + Array(byDigest[2..<17]) + [byDigest[17], byDigest[1]]
    for (offset, key) in insertionOrder.enumerated() {
      _ = try await store.record(
        width: 100 + offset, height: 100, for: key, owner: first, now: sameTime)
    }

    let expectedKeptDigests = Set(byDigest.dropFirst(2).map(MediaLayoutLockStore.digest(for:)))
    let inMemory = await store.snapshot(account: first.id)
    #expect(Set(inMemory.keys) == expectedKeptDigests)
    #expect(await store.aspectRatio(for: byDigest[0], account: first.id) == nil)
    #expect(await store.aspectRatio(for: byDigest[1], account: first.id) == nil)

    await store.flush()
    let reopened = MediaLayoutLockStore(root: root, capacityPerScope: 16)
    let persisted = await reopened.snapshot(account: first.id)
    #expect(Set(persisted.keys) == expectedKeptDigests)
  }

  @Test func trimsOversizedDiskSnapshotAndEnforcesCredentialIsolation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let base = Date(timeIntervalSince1970: 1_760_000_000)
    let writer = MediaLayoutLockStore(root: root, capacityPerScope: 32, flushDelay: .seconds(3_600))
    for index in 0..<22 {
      _ = try await writer.record(
        width: 100 + index, height: 100, for: "snap-\(index)", owner: first,
        now: base.addingTimeInterval(TimeInterval(index)))
    }
    await writer.flush()

    // Reopen with a smaller capacity and an authority; reading keeps the snapshot intact until
    // a mutating write trims all excess entries deterministically.
    let authority = CredentialRevisionAuthority()
    authority.record(account: first, revision: 1)
    let reader = MediaLayoutLockStore(
      root: root, capacityPerScope: 16, credentialAuthority: authority,
      flushDelay: .seconds(3_600))
    #expect(await reader.snapshot(account: first.id).count == 22)

    // Duplicate dimensions remain a no-op even on an oversized loaded snapshot.
    _ = try await reader.record(
      width: 100, height: 100, for: "snap-0", owner: first, now: base.addingTimeInterval(999))
    #expect(await reader.snapshot(account: first.id).count == 22)

    // Next mutating write trims all excess entries down to the 16 newest entries.
    _ = try await reader.record(
      width: 300, height: 100, for: "snap-22", owner: first, now: base.addingTimeInterval(22))
    let trimmed = await reader.snapshot(account: first.id)
    let expectedKept = Set((7...22).map { MediaLayoutLockStore.digest(for: "snap-\($0)") })
    #expect(Set(trimmed.keys) == expectedKept)
    await reader.flush()

    let reloaded = MediaLayoutLockStore(root: root, capacityPerScope: 16)
    #expect(Set(await reloaded.snapshot(account: first.id).keys) == expectedKept)

    // Superseded session generation is rejected without mutating memory, and removal invalidates cache.
    let firstGen2 = AccountRef(id: first.id, sessionGeneration: 2)
    authority.record(account: firstGen2, revision: 1)
    await reader.synchronizeAccount(firstGen2)
    await #expect(throws: OwnershipError.superseded) {
      _ = try await reader.record(
        width: 400, height: 100, for: "superseded", owner: first, now: base.addingTimeInterval(30))
    }
    #expect(await reader.aspectRatio(for: "superseded", account: first.id) == nil)
    try await reader.clearIfNotActive(account: first.id)
    #expect(await reader.snapshot(account: first.id).count == 16)

    authority.removeAccount(first.id)
    try await reader.clearIfNotActive(account: first.id)
    #expect(await reader.snapshot(account: first.id).isEmpty)
  }

  @Test func chatOutboxJournalPersistsPerAccountAndCleansRemovedAccounts() async throws {

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let journal = ChatOutboxJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try await journal.synchronize([first, second])
    let item = ChatOutboxItem(
      dedupKey: "dedup-1", conversationID: "conv-1", text: "Persisted outbox",
      createdAt: Date(timeIntervalSince1970: 1_760_000_000), attempts: 0, maxAttempts: 3,
      state: .queued)
    _ = try await journal.enqueue(item, for: first)
    #expect(try await journal.items(for: first) == [item])
    #expect(try await journal.items(for: second).isEmpty)

    let outboxDir = root.appendingPathComponent("ChatOutbox", isDirectory: true)
    let excluded = try outboxDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
      .isExcludedFromBackup
    #expect(excluded == true)

    let reopened = ChatOutboxJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try await reopened.synchronize([first, second])
    #expect(try await reopened.items(for: first) == [item])
    try await reopened.removeAccount(first.id)
    try await reopened.synchronize([second])
    let afterRemoval = ChatOutboxJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(root))
    try await afterRemoval.synchronize([first, second])
    #expect(try await afterRemoval.items(for: first).isEmpty)
  }

  @Test func chatOutboxEnforcesAtomicityCapacitySizeBudgetCrashRecoveryAndConfirmedTrimming()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_760_000_000)

    let journal = ChatOutboxJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try await journal.synchronize([first])

    // 1. Concurrent enqueues both persist durably without lost updates.
    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        _ = try await journal.enqueue(
          ChatOutboxItem(dedupKey: "c1", conversationID: "conv", text: "First", createdAt: now),
          for: first)
      }
      group.addTask {
        _ = try await journal.enqueue(
          ChatOutboxItem(dedupKey: "c2", conversationID: "conv", text: "Second", createdAt: now),
          for: first)
      }
      try await group.waitForAll()
    }
    let concurrentItems = try await journal.items(for: first)
    #expect(Set(concurrentItems.map(\.dedupKey)) == ["c1", "c2"])

    // 2. Oversized write (>262,144B) is rejected before writing; existing items stay intact.
    await #expect(throws: ChatError.messageTooLarge) {
      _ = try await journal.enqueue(
        ChatOutboxItem(
          dedupKey: "too-big", conversationID: "conv",
          text: String(repeating: "x", count: 270_000), createdAt: now),
        for: first)
    }
    #expect(try await journal.items(for: first).count == 2)

    // 3. Claim persists .dispatching; crash/reopen turns it into .uncertain (never auto-retried).
    let claim = try #require(try await journal.claimNext(for: first))
    #expect(claim.attempt == 1)
    #expect(claim.item.state == .dispatching(attempt: 1))
    let restarted = ChatOutboxJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    try await restarted.synchronize([first])
    let afterCrash = try await restarted.items(for: first)
    let crashedItem = try #require(afterCrash.first { $0.dedupKey == claim.dedupKey })
    #expect(crashedItem.state == .uncertain)
    // Stale settle for the old claim cannot overwrite after crash normalization.
    #expect(
      try await restarted.settle(claim, evidence: .confirmed(messageID: "stale")) == nil)
    // Read-only confirmation clears plaintext text while preserving reconciliation ID.
    let confirmed = try #require(
      try await restarted.confirmFromRead(
        dedupKey: claim.dedupKey, messageID: "srv-1", for: first))
    #expect(confirmed.state == .confirmed(messageID: "srv-1"))
    #expect(confirmed.text.isEmpty)

    // 4. Capacity 100 evicts confirmed items first and rejects when all 100 are pending.
    for index in 0..<99 {
      _ = try await restarted.enqueue(
        ChatOutboxItem(
          dedupKey: "pending-\(index)", conversationID: "conv", text: "p", createdAt: now),
        for: first)
    }
    // 100th pending item evicts the 1 confirmed item so total stays 100 pending.
    let itemsNow = try await restarted.items(for: first)
    #expect(itemsNow.count == 100)
    let allPending = itemsNow.allSatisfy(\.isPending)
    #expect(allPending)
    await #expect(throws: ChatError.outboxFull) {
      _ = try await restarted.enqueue(
        ChatOutboxItem(
          dedupKey: "overflow", conversationID: "conv", text: "nope", createdAt: now),
        for: first)
    }

    // 5. Legacy v1 file with queued && attempts > 0 normalizes to .uncertain on read.
    let legacyRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: legacyRoot) }
    let legacyJournal = ChatOutboxJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(legacyRoot))
    try await legacyJournal.synchronize([first])
    let legacySeed = ChatOutboxItem(
      dedupKey: "legacy-1", conversationID: "conv", text: "v1", createdAt: now, attempts: 1,
      maxAttempts: 3, state: .queued)
    let outboxFolder = legacyRoot.appendingPathComponent("ChatOutbox", isDirectory: true)
    try FileManager.default.createDirectory(at: outboxFolder, withIntermediateDirectories: true)
    struct LegacyRecord: Encodable {
      let version = 1
      let account: AccountID
      let items: [ChatOutboxItem]
    }
    let ownerFile = outboxFolder.appendingPathComponent(
      try Data.sortedJSON(first.id).sha256Hex + ".json")
    try JSONEncoder().encode(LegacyRecord(account: first.id, items: [legacySeed])).write(
      to: ownerFile)
    let loadedLegacy = try await legacyJournal.items(for: first)
    #expect(loadedLegacy.first?.state == .uncertain)

    // 6. Legacy confirmed record with residual plaintext is scrubbed on disk immediately on load (Q3=A).
    let scrubRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: scrubRoot) }
    let scrubJournal = ChatOutboxJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(scrubRoot))
    try await scrubJournal.synchronize([first])
    let scrubFolder = scrubRoot.appendingPathComponent("ChatOutbox", isDirectory: true)
    try FileManager.default.createDirectory(at: scrubFolder, withIntermediateDirectories: true)
    let secretText = "CONFIDENTIAL-LEGACY-PLAINTEXT-999"
    let legacyConfirmed = ChatOutboxItem(
      dedupKey: "confirmed-1", conversationID: "conv", text: secretText, createdAt: now,
      attempts: 1, maxAttempts: 3, state: .confirmed(messageID: "srv-confirmed"))
    let scrubFile = scrubFolder.appendingPathComponent(
      try Data.sortedJSON(first.id).sha256Hex + ".json")
    try JSONEncoder().encode(LegacyRecord(account: first.id, items: [legacyConfirmed])).write(
      to: scrubFile)
    let scrubbed = try await scrubJournal.items(for: first)
    #expect(scrubbed.first?.text.isEmpty == true)
    let rawOnDisk = try String(decoding: Data(contentsOf: scrubFile), as: UTF8.self)
    #expect(!rawOnDisk.contains(secretText))

    // 7. Same-process session generation advance turns previous generation's dispatching claim
    // into .uncertain instead of leaving it stuck.
    let genRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: genRoot) }
    let genJournal = ChatOutboxJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(genRoot))
    try await genJournal.synchronize([first])
    _ = try await genJournal.enqueue(
      ChatOutboxItem(dedupKey: "gen-1", conversationID: "conv", text: "hi", createdAt: now),
      for: first)
    let gen1Claim = try #require(try await genJournal.claimNext(for: first))
    #expect(gen1Claim.item.state == .dispatching(attempt: 1))
    let firstGen2 = AccountRef(id: first.id, sessionGeneration: 2)
    try await genJournal.synchronize([firstGen2])
    let afterGenAdvance = try await genJournal.items(for: firstGen2)
    #expect(afterGenAdvance.first?.state == .uncertain)

    // 8. Enqueue reserves .dispatching byte headroom so an accepted item can always be claimed.
    let capRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: capRoot) }
    let capJournal = ChatOutboxJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(capRoot))
    try await capJournal.synchronize([first])
    // Find an item size right under the limit where queued fits, and ensure any accepted item claims.
    let nearLimitText = String(repeating: "a", count: ChatOutboxJournal.maximumBytes - 200)
    let accepted = try? await capJournal.enqueue(
      ChatOutboxItem(
        dedupKey: "near-limit", conversationID: "conv", text: nearLimitText, createdAt: now),
      for: first)
    if accepted != nil {
      let claimed = try await capJournal.claimNext(for: first)
      #expect(claimed?.dedupKey == "near-limit")
    }
  }
}
