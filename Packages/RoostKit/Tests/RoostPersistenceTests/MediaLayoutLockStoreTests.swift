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
    let directory = root.appendingPathComponent("roost-media-layout-v1", isDirectory: true)
    for index in 0..<5 {
      _ = try await store.record(width: 100 + index, height: 100, for: "key-\(index)", owner: first)
    }
    #expect(await store.aspectRatio(for: "key-4", account: first.id) == 1.04)
    // Nothing is on disk until the coalesced flush.
    #expect(!FileManager.default.fileExists(atPath: directory.path))
    await store.flush()
    let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    #expect(files.count == 1)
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
