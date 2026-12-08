import Foundation
import RoostIdentity
import RoostText
import Synchronization
import Testing

@testable import RoostDomain
@testable import RoostPersistence

@Suite(.serialized, .timeLimit(.minutes(1)))
struct AccountReceiptStoreTests {
  private struct SampleReceipt: Codable, Sendable, Equatable {
    let payload: String
  }

  private let first = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)
  private let second = AccountRef(id: AccountID(userID: "100002"), sessionGeneration: 1)

  private final class BlockingGate: Sendable {
    private struct State: Sendable {
      var entered = false
      var waiter: CheckedContinuation<Void, Never>?
    }

    private let state = Mutex(State())
    private let releaseSemaphore = DispatchSemaphore(value: 0)
    private let label: String

    init(_ label: String) {
      self.label = label
    }

    func enterAndWait(timeout: DispatchTimeInterval = .seconds(10)) {
      let waiter = state.withLock { s -> CheckedContinuation<Void, Never>? in
        s.entered = true
        let w = s.waiter
        s.waiter = nil
        return w
      }
      waiter?.resume()
      if releaseSemaphore.wait(timeout: .now() + timeout) != .success {
        Issue.record("Timed out waiting on test semaphore: \(label)")
      }
    }

    @MainActor
    func waitUntilEntered() async {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let alreadyEntered = state.withLock { s -> Bool in
          if s.entered { return true }
          s.waiter = continuation
          return false
        }
        if alreadyEntered { continuation.resume() }
      }
    }

    func release() {
      releaseSemaphore.signal()
    }
  }

  @MainActor
  private static func sleepOffCooperativePool(_ interval: DispatchTimeInterval) async {
    await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + interval) {
        continuation.resume()
      }
    }
  }

  private static func startOffCooperativePool<T: Sendable>(
    _ operation: @escaping @Sendable () throws -> T
  ) -> Task<T, any Error> {
    Task {
      try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
          do {
            continuation.resume(returning: try operation())
          } catch {
            continuation.resume(throwing: error)
          }
        }
      }
    }
  }

  private static func waitBounded(
    _ semaphore: DispatchSemaphore,
    timeout: DispatchTimeInterval = .seconds(10),
    label: String
  ) {
    if semaphore.wait(timeout: .now() + timeout) != .success {
      Issue.record("Timed out waiting on test semaphore: \(label)")
    }
  }

  @Test func applicationSupportRootRejectsCachesAndTemporaryDirectories() throws {
    let caches = try #require(
      FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
    #expect(throws: ApplicationSupportRootError.cacheDirectoryForbidden) {
      _ = try ApplicationSupportRoot.validated(caches)
    }
    #expect(throws: ApplicationSupportRootError.cacheDirectoryForbidden) {
      _ = try ApplicationSupportRoot.validated(
        caches.appendingPathComponent("Roost/ProfileEditing", isDirectory: true))
    }
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    #expect(throws: ApplicationSupportRootError.temporaryDirectoryForbidden) {
      _ = try ApplicationSupportRoot.validated(tempDir)
    }
    #expect(throws: ApplicationSupportRootError.temporaryDirectoryForbidden) {
      _ = try ApplicationSupportRoot.validated(URL(fileURLWithPath: "/tmp/roost-forbidden"))
    }
    // R14: non-file URLs, device nodes (/dev/null), and existing regular files are rejected.
    #expect(throws: ApplicationSupportRootError.invalidDirectory) {
      _ = try ApplicationSupportRoot.validated(URL(string: "https://example.invalid/roost")!)
    }
    #expect(throws: ApplicationSupportRootError.invalidDirectory) {
      _ = try ApplicationSupportRoot.validated(URL(fileURLWithPath: "/dev/null"))
    }
    let supportBase = try FileManager.default.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    let regularFile = supportBase.appendingPathComponent("roost-file-probe-\(UUID().uuidString)")
    try Data("not-a-dir".utf8).write(to: regularFile)
    defer { try? FileManager.default.removeItem(at: regularFile) }
    #expect(throws: ApplicationSupportRootError.invalidDirectory) {
      _ = try ApplicationSupportRoot.validated(regularFile)
    }
    let testRoot = try ApplicationSupportRoot.temporaryForTesting(tempDir)
    #expect(testRoot.url == tempDir)
    #expect(throws: ApplicationSupportRootError.cacheDirectoryForbidden) {
      _ = try ApplicationSupportRoot.temporaryForTesting(caches)
    }
  }

  @Test func accountReceiptStoragePreservesDiskOnSyncAndRemovesExplicitly() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let root = try ApplicationSupportRoot.temporaryForTesting(dir)
    var storage = AccountReceiptStorage(root: root, name: "TestReceipts", folders: false)
    try storage.synchronize([first, second])

    let small = SampleReceipt(payload: "ok")
    try storage.write(
      small, to: try storage.file(first), maximumBytes: 64,
      tooLarge: ReceiptStoreError.exceedsBudget)
    let readFirst: SampleReceipt? = try storage.read(
      try storage.file(first), maximumBytes: 64, corrupt: ReceiptStoreError.corrupt)
    let readSecond: SampleReceipt? = try storage.read(
      try storage.file(second), maximumBytes: 64, corrupt: ReceiptStoreError.corrupt)
    #expect(readFirst == small)
    #expect(readSecond == nil)

    // Oversized write fails before modifying disk; previous receipt stays readable.
    #expect(throws: ReceiptStoreError.exceedsBudget) {
      try storage.write(
        SampleReceipt(payload: String(repeating: "z", count: 200)), to: try storage.file(first),
        maximumBytes: 64, tooLarge: ReceiptStoreError.exceedsBudget)
    }
    let afterOversized: SampleReceipt? = try storage.read(
      try storage.file(first), maximumBytes: 64, corrupt: ReceiptStoreError.corrupt)
    #expect(afterOversized == small)

    // Omitting `first` from synchronized owners (e.g. corrupt registry row) revokes access
    // WITHOUT deleting its durable receipt file on disk.
    try storage.synchronize([second])
    #expect(throws: OwnershipError.superseded) {
      _ = try storage.file(first)
    }
    try storage.synchronize([first, second])
    let preserved: SampleReceipt? = try storage.read(
      try storage.file(first), maximumBytes: 64, corrupt: ReceiptStoreError.corrupt)
    #expect(preserved == small)

    // Explicit authoritative removal deletes the file on disk and prevents re-login inheritance.
    try storage.removeAccount(first.id)
    let relogged = AccountRef(id: first.id, sessionGeneration: 2)
    try storage.synchronize([relogged, second])
    let afterRemoval: SampleReceipt? = try storage.read(
      try storage.file(relogged), maximumBytes: 64, corrupt: ReceiptStoreError.corrupt)
    #expect(afterRemoval == nil)
  }

  @Test func durableAccountReceiptsRemovesAllSevenLedgersForRemovedAccountOnly() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let root = try ApplicationSupportRoot.temporaryForTesting(dir)
    let poll = PollVoteJournal(root: root)
    let outbox = ChatOutboxJournal(root: root)
    try await poll.synchronize([first, second])
    try await outbox.synchronize([first, second])

    let pollFirst = PollVoteTarget(
      owner: first, post: PostIdentity(postID: "p1"), cardURI: "card://1")
    let pollSecond = PollVoteTarget(
      owner: second, post: PostIdentity(postID: "p2"), cardURI: "card://2")
    let choice1 = PollChoiceID("choice1")
    let choice2 = PollChoiceID("choice2")
    try await poll.claim(choice1, for: pollFirst)
    try await poll.claim(choice2, for: pollSecond)
    _ = try await outbox.enqueue(
      ChatOutboxItem(
        dedupKey: "d1", conversationID: "c1", text: "hi", createdAt: .now), for: first)
    _ = try await outbox.enqueue(
      ChatOutboxItem(
        dedupKey: "d2", conversationID: "c2", text: "yo", createdAt: .now), for: second)

    // Corrupt row omits `first` during synchronize: durable receipts for `first` MUST survive.
    try await poll.synchronize([second])
    try await outbox.synchronize([second])
    try await poll.synchronize([first, second])
    try await outbox.synchronize([first, second])
    #expect(try await poll.receipt(for: pollFirst)?.choice == choice1)
    #expect(try await outbox.items(for: first).count == 1)

    // Authoritative removal wipes `first` across all ledgers while preserving `second`.
    try DurableAccountReceipts(root: root).removeAccount(first.id)
    let reloggedFirst = AccountRef(id: first.id, sessionGeneration: 2)
    try await poll.synchronize([reloggedFirst, second])
    try await outbox.synchronize([reloggedFirst, second])
    let pollRelogged = PollVoteTarget(
      owner: reloggedFirst, post: PostIdentity(postID: "p1"), cardURI: "card://1")
    #expect(try await poll.receipt(for: pollRelogged) == nil)
    #expect(try await outbox.items(for: reloggedFirst).isEmpty)
    #expect(try await poll.receipt(for: pollSecond)?.choice == choice2)
    #expect(try await outbox.items(for: second).count == 1)
  }

  @Test @MainActor func gatedAttachmentStoreDrainsInFlightCopyAndRejectsStaleOwnerAcrossRemoval()
    async throws
  {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let sourceFile = dir.appendingPathComponent("sample.jpg")
    try Data("photo-bytes".utf8).write(to: sourceFile)

    let entered = AsyncStream<Void>.makeStream()
    let allowCopyProceed = DispatchSemaphore(value: 0)
    defer { allowCopyProceed.signal() }
    let store = AttachmentStore(
      root: dir, gated: true,
      onBeforeCopy: { _ in
        entered.continuation.yield(())
        Self.waitBounded(allowCopyProceed, label: "allowCopyProceed")
      })
    store.synchronize([first])

    // Start an in-flight copy off the Swift cooperative pool so blocking on the test gate never
    // starves cooperative threads on low-core runners.
    let firstOwner = first
    let copyTask = Self.startOffCooperativePool {
      try store.importFile(from: sourceFile, owner: firstOwner, contentType: "image/jpeg")
    }
    var iterator = entered.stream.makeAsyncIterator()
    _ = await iterator.next()

    // Trigger authoritative removal while the copy is paused in flight.
    let removalTask = Task { @MainActor in
      try await store.drainAndRemoveAccount(first.id)
    }
    // Give removal a moment to enter drainWaiters before releasing the paused copy.
    await Self.sleepOffCooperativePool(.milliseconds(30))
    allowCopyProceed.signal()

    await #expect(throws: OwnershipError.superseded) {
      _ = try await copyTask.value
    }
    try await removalTask.value

    // Stale owner attempting a new import after removal is immediately rejected without recreating
    // the account directory on disk, and gated stores reject untyped AccountID imports.
    #expect(throws: OwnershipError.superseded) {
      _ = try store.importFile(from: sourceFile, owner: first.id, contentType: "image/jpeg")
    }
    // R2: a stale snapshot containing the retired generation cannot re-open admission.
    store.synchronize([first, second], revision: 1)
    #expect(throws: OwnershipError.superseded) {
      _ = try store.importFile(from: sourceFile, owner: first, contentType: "image/jpeg")
    }

    // Re-login with a strictly newer session generation re-opens admission cleanly without old files.
    let relogged = AccountRef(id: first.id, sessionGeneration: 2)
    store.synchronize([relogged, second], revision: 2)
    allowCopyProceed.signal()
    let imported = try store.importFile(
      from: sourceFile, owner: relogged, contentType: "image/jpeg")
    #expect(
      FileManager.default.fileExists(
        atPath: try store.url(for: imported, owner: relogged.id).path))
  }

  /// Guards R1 & R5: an in-flight durable journal write (ListCreationJournal) paused before atomic
  /// commit is drained and rejected by `DurableAccountReceipts.drainAndRemoveAccount`, while
  /// `SensitiveSettingsJournal` and active `ListBannerFileJournal` preparations for the removed
  /// account are wiped without disturbing another account.
  @Test @MainActor
  func durableReceiptsBarrierDrainsInFlightJournalWriteAndWipesSensitiveAndBannerFiles()
    async throws
  {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let root = try ApplicationSupportRoot.temporaryForTesting(dir)

    let writeGate = BlockingGate("allowWrite")
    defer { writeGate.release() }
    let fence = DurableAccountReceipts(root: root) { account in
      if account == AccountID(userID: "100001") {
        writeGate.enterAndWait()
      }
    }
    fence.synchronize([first, second], revision: 1)

    let listJournal = ListCreationJournal(root: root, fence: fence)
    let sensitiveJournal = SensitiveSettingsJournal(root: root, fence: fence)
    let bannerFiles = ListBannerFileJournal(root: root, fence: fence)
    fence.registerRemover { account in
      try await listJournal.removeAccount(account)
      try await sensitiveJournal.removeAccount(account)
      try bannerFiles.removeAccount(account)
    }
    try await listJournal.synchronize([first, second])

    // Seed second account's receipts & files to prove isolation.
    let details = ListDetails(name: "Roost List", description: "", isPrivate: false)
    _ = try await listJournal.claim(details, owner: second)
    // Seed a pending sensitive attempt and banner preparation for both accounts.
    let firstAttempt = SensitiveSettingsAttempt(owner: first, desired: true)
    let secondAttempt = SensitiveSettingsAttempt(owner: second, desired: true)
    let firstBannerID = try {
      let noPauseFence = DurableAccountReceipts(root: root)
      let helperBanner = ListBannerFileJournal(root: root, fence: noPauseFence)
      let id = try helperBanner.begin(owner: first)
      try helperBanner.withDirectory(id, owner: first) { folder in
        try Data([0xFF, 0xD8]).write(to: folder.appendingPathComponent("\(UUID().uuidString).jpg"))
      }
      return id
    }()
    let secondBannerID = try bannerFiles.begin(owner: second)
    try await SensitiveSettingsJournal(root: root).begin(firstAttempt)
    try await SensitiveSettingsJournal(root: root).begin(secondAttempt)
    #expect(try bannerFiles.pendingIDs().contains(firstBannerID))

    // Start an in-flight ListCreationJournal write for `first` that pauses inside the shared fence.
    let claimTask = Task.detached { [listJournal, first] in
      try await listJournal.claim(details, owner: first)
    }
    await writeGate.waitUntilEntered()

    // Authoritative removal closes the gate, drains the paused write, and wipes all ledgers.
    let removalTask = Task { @MainActor in
      try await fence.drainAndRemoveAccount(first.id)
    }
    await Self.sleepOffCooperativePool(.milliseconds(30))
    writeGate.release()

    await #expect(throws: OwnershipError.superseded) {
      _ = try await claimTask.value
    }
    try await removalTask.value

    // Re-login with same ID gen 2 must observe zero resurrected receipts across all ledgers.
    let relogged = AccountRef(id: first.id, sessionGeneration: 2)
    fence.synchronize([relogged, second], revision: 2)
    try await listJournal.synchronize([relogged, second])
    #expect(try await listJournal.receipt(owner: relogged) == nil)
    #expect(try await sensitiveJournal.pending(owner: first.id) == nil)
    #expect(!((try bannerFiles.pendingIDs()).contains(firstBannerID)))

    // Second account's durable receipts and banner preparation remain intact.
    #expect(try await listJournal.receipt(owner: second) != nil)
    #expect(try await sensitiveJournal.pending(owner: second.id) != nil)
    #expect(try bannerFiles.pendingIDs().contains(secondBannerID))
  }

  @Test func unifiedDispatchFenceEnforcesClockSessionAndMonotonicSequence() throws {
    let clock = RequestObservationClock()
    let otherClock = RequestObservationClock()
    let obs1 = try clock.begin(first)
    let obs2 = try clock.begin(first)
    let nextSession = AccountRef(id: first.id, sessionGeneration: 2)
    let obsNextSession = try clock.begin(nextSession)
    let obsOtherClock = try otherClock.begin(first)

    let fence = DispatchFence(obs1)
    #expect(!fence.precedes(obs1))
    #expect(fence.precedes(obs2))
    #expect(!fence.precedes(obsNextSession))
    #expect(!fence.precedes(obsOtherClock))

    let decoded = try JSONDecoder().decode(DispatchFence.self, from: JSONEncoder().encode(fence))
    #expect(decoded == fence)
  }

  /// Guards R1/R2 failure-snapshot race, MutedKeywordJournal cross-generation claims, R5 banner
  /// partition isolation + AccountRef fencing, R14 dangling symlinks / `/dev`, and retain-cycle
  /// cleanup on `DurableAccountReceipts`.
  @Test func removalFailureRetainsRetiredGenerationAndBreaksRetainCycleAndValidatesRoots()
    async throws
  {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-r3-round-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let root = try ApplicationSupportRoot.temporaryForTesting(dir)

    // 1. R1/R2: G1 valid -> signingOut snapshot omits G1 -> beginRemoval(G1.id) -> higher-revision
    // failure snapshot re-contains G1 -> BOTH AttachmentStore and DurableAccountReceipts reject G1!
    let attachments = AttachmentStore(root: dir, gated: true)
    let fence = DurableAccountReceipts(root: root)
    attachments.synchronize([first, second], revision: 1)
    fence.synchronize([first, second], revision: 1)
    attachments.synchronize([second], revision: 2)
    fence.synchronize([second], revision: 2)
    attachments.beginRemoval(first.id)
    fence.beginRemoval(first.id)
    attachments.synchronize([first, second], revision: 3)
    fence.synchronize([first, second], revision: 3)
    let sample = dir.appendingPathComponent("sample.txt")
    try Data("hello".utf8).write(to: sample)
    #expect(throws: OwnershipError.superseded) {
      _ = try attachments.importFile(from: sample, owner: first, contentType: "text/plain")
    }
    #expect(!fence.isAdmitted(owner: first))

    // 2. R1: MutedKeywordJournal cross-generation claim is cleared on removal & superseded by G2.
    let muted = MutedKeywordJournal(root: root, fence: fence)
    let g1Token = try muted.acquire(owner: first)
    #expect(muted.active(owner: first))
    try muted.removeAccount(first.id)
    let g2 = AccountRef(id: first.id, sessionGeneration: 2)
    let g2Token = try muted.acquire(owner: g2)
    #expect(muted.active(owner: g2))
    muted.release(g1Token, owner: first)
    #expect(muted.active(owner: g2))
    muted.release(g2Token, owner: g2)
    #expect(!muted.active(owner: g2))

    // 3. R5: Banner preparation rejects delayed G1 after G2 re-login, and corrupt receipt in B's
    // partition does not block A's removal while B's files remain intact.
    fence.synchronize([g2, second], revision: 4)
    let banners = ListBannerFileJournal(root: root, fence: fence)
    #expect(throws: OwnershipError.superseded) {
      _ = try banners.begin(owner: first)
    }
    let g2Banner = try banners.begin(owner: g2)
    let bBanner = try banners.begin(owner: second)
    let bDigest = try Data.sortedJSON(second.id).sha256Hex
    let corruptB = dir.appendingPathComponent(
      "ListBannerPreparation/receipts/\(bDigest)/\(UUID().uuidString).json")
    try Data("{bad-json".utf8).write(to: corruptB)
    try banners.removeAccount(g2.id)
    #expect(!(try banners.pendingIDs().contains(g2Banner)))
    #expect(try banners.pendingIDs().contains(bBanner))

    // 4. New P2 Retain Cycle: weak journal & fence both deallocate cleanly after unregister.
    weak var weakFence: DurableAccountReceipts?
    weak var weakOutbox: ChatOutboxJournal?
    do {
      let localFence = DurableAccountReceipts(root: root)
      let localOutbox = ChatOutboxJournal(root: root, fence: localFence)
      let token = localFence.registerRemover { [weak localOutbox] account in
        try await localOutbox?.removeAccount(account)
      }
      weakFence = localFence
      weakOutbox = localOutbox
      localFence.unregisterRemover(token)
    }
    #expect(weakFence == nil)
    #expect(weakOutbox == nil)

    // 5. R14: Dangling leaf symlink and `/dev` rejected by BOTH validated and temporaryForTesting.
    let dangling = dir.appendingPathComponent("dangling-root")
    try FileManager.default.createSymbolicLink(
      atPath: dangling.path, withDestinationPath: dir.appendingPathComponent("missing-target").path)
    #expect(throws: ApplicationSupportRootError.invalidDirectory) {
      _ = try ApplicationSupportRoot.temporaryForTesting(dangling)
    }
    #expect(throws: ApplicationSupportRootError.invalidDirectory) {
      _ = try ApplicationSupportRoot.temporaryForTesting(URL(fileURLWithPath: "/dev"))
    }
    #expect(throws: ApplicationSupportRootError.invalidDirectory) {
      _ = try ApplicationSupportRoot.validated(URL(fileURLWithPath: "/dev"))
    }
  }

  /// Guards R5 P2: corrupt legacy flat banner receipts fail account removal instead of silently
  /// reporting removal complete while target files remain, while another account's partitioned
  /// corruption remains isolated.
  @Test func corruptLegacyFlatBannerReceiptFailsRemovalWhilePartitionedAccountRemainsIsolated()
    async throws
  {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-r5-flat-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let root = try ApplicationSupportRoot.temporaryForTesting(dir)
    let fence = DurableAccountReceipts(root: root)
    let banners = ListBannerFileJournal(root: root, fence: fence)
    fence.synchronize([first, second], revision: 1)

    let flatID = UUID()
    let receiptsRoot = dir.appendingPathComponent(
      "ListBannerPreparation/receipts", isDirectory: true)
    let filesDir = dir.appendingPathComponent(
      "ListBannerPreparation/files/\(flatID.uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: receiptsRoot, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)
    // Nit-1: Use a valid UUID image filename so v1 vs v2 tests isolate the receipt version check.
    let validImageFile = filesDir.appendingPathComponent("\(UUID().uuidString).jpg")
    try Data([0xFF, 0xD8]).write(to: validImageFile)
    let flatReceipt = receiptsRoot.appendingPathComponent("\(flatID.uuidString).json")
    try Data("{corrupt-legacy".utf8).write(to: flatReceipt)

    #expect(throws: ListBannerFileJournal.Failure.corrupt) {
      try banners.removeAccount(first.id)
    }
    #expect(throws: ListBannerFileJournal.Failure.corrupt) {
      try fence.removeAccount(first.id)
    }

    // R5 P2 + Nit-1: Unknown version (`version: 2`) legacy flat receipt with a valid UUID file
    // must fail closed identically on BOTH hot (`ListBannerFileJournal`) and cold
    // (`DurableAccountReceipts`), while switching ONLY `version` to `1` cleans it on both paths.
    let unsupportedPayload = try JSONSerialization.data(withJSONObject: [
      "version": 2,
      "id": flatID.uuidString,
      "account": ["provider": first.id.provider.rawValue, "userID": first.id.userID],
    ])
    try unsupportedPayload.write(to: flatReceipt)
    #expect(throws: ListBannerFileJournal.Failure.corrupt) {
      try banners.removeAccount(first.id)
    }
    #expect(throws: ListBannerFileJournal.Failure.corrupt) {
      try fence.removeAccount(first.id)
    }
    #expect(FileManager.default.fileExists(atPath: validImageFile.path))

    let validV1Payload = try JSONSerialization.data(withJSONObject: [
      "version": 1,
      "id": flatID.uuidString,
      "account": ["provider": first.id.provider.rawValue, "userID": first.id.userID],
    ])
    try validV1Payload.write(to: flatReceipt)
    try banners.removeAccount(first.id)
    #expect(!FileManager.default.fileExists(atPath: filesDir.path))
    #expect(!FileManager.default.fileExists(atPath: flatReceipt.path))

    // Repeat v1 single-variable positive check on cold DurableAccountReceipts path.
    try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)
    try Data([0xFF, 0xD8]).write(to: validImageFile)
    try validV1Payload.write(to: flatReceipt)
    try fence.removeAccount(first.id)
    #expect(!FileManager.default.fileExists(atPath: filesDir.path))
    #expect(!FileManager.default.fileExists(atPath: flatReceipt.path))

    // P2-7: A receipt belonging to `second` placed inside `first`'s partition MUST fail closed
    // with `Failure.corrupt` BEFORE issuing any file deletions.
    final class RecordingBannerIO: ListBannerFileIO {
      let removed = Mutex<[URL]>([])
      func save(_ data: Data, to file: URL) throws {
        try SystemListBannerFileIO().save(data, to: file)
      }
      func remove(_ file: URL) throws {
        removed.withLock { $0.append(file) }
        try FileManager.default.removeItem(at: file)
      }
    }
    let mismatchedID = UUID()
    let firstDigest = try Data.sortedJSON(first.id).sha256Hex
    let firstPartition = receiptsRoot.appendingPathComponent(firstDigest, isDirectory: true)
    let mismatchedFilesDir = dir.appendingPathComponent(
      "ListBannerPreparation/files/\(mismatchedID.uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: firstPartition, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
      at: mismatchedFilesDir, withIntermediateDirectories: true)
    let secondFile = mismatchedFilesDir.appendingPathComponent("\(UUID().uuidString).jpg")
    try Data([0xFF, 0xD8]).write(to: secondFile)
    let mismatchedReceipt = firstPartition.appendingPathComponent("\(mismatchedID.uuidString).json")
    try JSONSerialization.data(withJSONObject: [
      "version": 1,
      "id": mismatchedID.uuidString,
      "account": ["provider": second.id.provider.rawValue, "userID": second.id.userID],
    ]).write(to: mismatchedReceipt)
    let recordingIO = RecordingBannerIO()
    let recordingJournal = ListBannerFileJournal(root: root, io: recordingIO, fence: fence)
    #expect(throws: ListBannerFileJournal.Failure.corrupt) {
      try recordingJournal.removeAccount(first.id)
    }
    #expect(recordingIO.removed.withLock { $0.isEmpty })
    #expect(FileManager.default.fileExists(atPath: secondFile.path))
    try FileManager.default.removeItem(at: mismatchedReceipt)
    try FileManager.default.removeItem(at: mismatchedFilesDir)

    // Once the corrupt/unsupported legacy flat file is cleared, corruption inside B's partitioned
    // folder still does not block A's removal.
    let bDigest = try Data.sortedJSON(second.id).sha256Hex
    let bPartition = receiptsRoot.appendingPathComponent(bDigest, isDirectory: true)
    try FileManager.default.createDirectory(at: bPartition, withIntermediateDirectories: true)
    try Data("{corrupt-b".utf8).write(
      to: bPartition.appendingPathComponent("\(UUID().uuidString).json"))
    try banners.removeAccount(first.id)
    try fence.removeAccount(first.id)
  }

  /// Guards P2-1 (staged archive publish blocked by removal authority) and P2-4 (additional root
  /// manifest cross-instance merge, write-failure retry, and fail-closed on corruption).
  @Test @MainActor func stagedArchivePublishBlockedAfterRemovalAndAdditionalRootManifestIsDurable()
    async throws
  {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-p2-1-4-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    // 1. P2-1: Pausing right after staging the profile archive while `authority.removeAccount`
    // fires MUST reject the atomic publish with `TimelineCacheError.superseded` and leave 0 files.
    let authority = CredentialRevisionAuthority()
    authority.record(account: first, revision: 1)
    let publishGate = BlockingGate("allowPublish")
    defer { publishGate.release() }
    let writer = AtomicCacheFile(stage: { data, temporary in
      try AtomicCacheFile.writeStage(data, temporary, synchronize: nil)
      if data.range(of: Data("\"p2_1_target\"".utf8)) != nil {
        publishGate.enterAndWait()
      }
    })
    let cacheRoot = dir.appendingPathComponent("cache", isDirectory: true)
    let cache = try TimelineFileCache(
      root: cacheRoot, policy: .standard, writer: writer, credentialAuthority: authority)
    await cache.synchronizeAccount(first)
    let user = UserIdentity(userID: "u-p2-1")
    let query = EntityLookup.userByID(user).queryIdentity(account: first.id)
    let ticket = try await cache.prepareEntityWrite(query: query, owner: first)
    var rel = UserRelationship(account: first.id, user: user)
    rel.fields[.following] = true
    var userRec = UserRecord(id: user)
    userRec.username = "p2_1_target"
    let archive = TimelineArchive(
      query: query, users: [userRec], relationships: [rel], fetchedAt: Date())

    let saveTask = Task.detached {
      try await cache.saveEntityLookup(
        relationship: rel, profileArchive: archive, ticket: ticket, order: 1, credentialRevision: 1)
    }
    await publishGate.waitUntilEntered()
    authority.removeAccount(first.id)
    await authority.drainActivePublishes(for: first.id)
    try TimelineFileCache.removeAccountDirectoryOnDisk(root: cacheRoot, account: first.id)
    publishGate.release()
    await #expect(throws: TimelineCacheError.superseded) {
      _ = try await saveTask.value
    }
    await cache.close()
    let reopenedCache = try TimelineFileCache(root: cacheRoot)
    await reopenedCache.synchronizeAccount(first)
    if case .hit = try await reopenedCache.read(query: query, owner: first) {
      Issue.record("Staged archive must NOT be published after account removal")
    }

    // 2. P2-4: Dual instances on the same primary root merge additional roots without overwriting,
    // write failures do not poison in-memory state (allowing retry), and corrupt manifest fails closed.
    let primary = try ApplicationSupportRoot.temporaryForTesting(
      dir.appendingPathComponent("primary", isDirectory: true))
    let extraA = try ApplicationSupportRoot.temporaryForTesting(
      dir.appendingPathComponent("extraA", isDirectory: true))
    let extraB = try ApplicationSupportRoot.temporaryForTesting(
      dir.appendingPathComponent("extraB", isDirectory: true))
    let extraC = try ApplicationSupportRoot.temporaryForTesting(
      dir.appendingPathComponent("extraC", isDirectory: true))
    let fence1 = DurableAccountReceipts(root: primary)
    let fence2 = DurableAccountReceipts(root: primary)
    try fence1.registerAdditionalRoot(extraA)
    try fence2.registerAdditionalRoot(extraB)
    let idA = try ListBannerFileJournal(root: extraA).begin(owner: first)
    let idB = try ListBannerFileJournal(root: extraB).begin(owner: first)
    let reopenedFence = DurableAccountReceipts(root: primary)
    try reopenedFence.removeAccount(first.id)
    #expect(!(try ListBannerFileJournal(root: extraA).pendingIDs().contains(idA)))
    #expect(!(try ListBannerFileJournal(root: extraB).pendingIDs().contains(idB)))

    // Simulate a manifest write failure by placing a directory at the manifest path, then recover
    // and verify retrying `registerAdditionalRoot(extraC)` succeeds.
    let manifestURL = primary.url.appendingPathComponent("additional-roots-v1.json")
    try FileManager.default.removeItem(at: manifestURL)
    try FileManager.default.createDirectory(at: manifestURL, withIntermediateDirectories: true)
    #expect(throws: (any Error).self) {
      try fence1.registerAdditionalRoot(extraC)
    }
    // Corrupt manifest must also fail closed during `removeAccount`.
    #expect(throws: ReceiptStoreError.corrupt) {
      try reopenedFence.removeAccount(first.id)
    }
    try FileManager.default.removeItem(at: manifestURL)
    try fence1.registerAdditionalRoot(extraC)
    let idC = try ListBannerFileJournal(root: extraC).begin(owner: first)
    try DurableAccountReceipts(root: primary).removeAccount(first.id)
    #expect(!(try ListBannerFileJournal(root: extraC).pendingIDs().contains(idC)))
  }

  /// Guards R7 P2: cancellation occurring inside `AtomicCacheFile.write` specifically while
  /// staging the profile archive (not the earlier relationship overlay) must propagate
  /// `CancellationError` out of `saveEntityLookup` instead of being downgraded to `false`.
  @Test func stagedProfileArchiveCancellationPropagatesCancellationError() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-r7-stage-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let cancelHolder = Mutex<Task<Bool, any Error>?>(nil)
    let cancelledOnArchive = Mutex(false)
    let writer = AtomicCacheFile(stage: { data, temporary in
      try AtomicCacheFile.writeStage(data, temporary, synchronize: nil)
      if data.range(of: Data("\"staged\"".utf8)) != nil {
        cancelledOnArchive.withLock { $0 = true }
        cancelHolder.withLock { $0?.cancel() }
      }
    })
    let cache = try TimelineFileCache(root: dir, policy: .standard, writer: writer)
    await cache.synchronizeAccount(first)
    let user = UserIdentity(userID: "u-stage-cancel")
    let query = EntityLookup.userByID(user).queryIdentity(account: first.id)
    let ticket = try await cache.prepareEntityWrite(query: query, owner: first)
    var rel = UserRelationship(account: first.id, user: user)
    rel.fields[.following] = true
    var userRec = UserRecord(id: user)
    userRec.username = "staged"
    let archive = TimelineArchive(
      query: query, users: [userRec], relationships: [rel], fetchedAt: Date())

    let task = Task<Bool, any Error> {
      try await cache.saveEntityLookup(
        relationship: rel, profileArchive: archive, ticket: ticket, order: 1)
    }
    cancelHolder.withLock { $0 = task }
    await #expect(throws: CancellationError.self) {
      _ = try await task.value
    }
    #expect(cancelledOnArchive.withLock { $0 })
    #expect(await cache.activeEntityWriteCount == 0)
  }

  /// Guards Round 8 P2-1 (viewport sidecar publish barrier, strict default credentialRevision,
  /// linearized concurrent publish across two TimelineFileCache instances sharing one root) and
  /// P2-4 (symmetric allowTemporaryForTesting validation on manifest registration).
  @Test @MainActor
  func viewportBarrierStrictCredentialRevisionLinearizedPublishAndSymmetricManifestValidation()
    async throws
  {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-r9-barrier-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    // 1. P2-1a: Viewport sidecar `updateViewport` enforces `publishGate` and refuses to recreate
    // the account directory or leave a `.viewport` sidecar after removal.
    let authority = CredentialRevisionAuthority()
    authority.record(account: first, revision: 1)
    let viewportGate = BlockingGate("allowViewportPublish")
    defer { viewportGate.release() }
    let viewportWriter = AtomicCacheFile(stage: { data, temporary in
      try AtomicCacheFile.writeStage(data, temporary, synchronize: nil)
      if data.range(of: Data("\"anchor-r9\"".utf8)) != nil {
        viewportGate.enterAndWait()
      }
    })
    let viewportRoot = dir.appendingPathComponent("viewport-cache", isDirectory: true)
    let viewportCache = try TimelineFileCache(
      root: viewportRoot, policy: .standard, writer: viewportWriter, credentialAuthority: authority)
    await viewportCache.synchronizeAccount(first)
    let vpUser = UserIdentity(userID: "u-vp-r9")
    let vpQuery = EntityLookup.userByID(vpUser).queryIdentity(account: first.id)
    let vpTicket = try await viewportCache.prepareWrite(query: vpQuery, owner: first)
    let vpArchive = TimelineArchive(
      query: vpQuery, users: [UserRecord(id: vpUser)], fetchedAt: Date())
    try await viewportCache.write(vpArchive, ticket: vpTicket)
    let anchor = ViewportAnchor(entryID: "anchor-r9", offset: 42)
    let vpTask = Task.detached {
      try await viewportCache.updateViewport(anchor, query: vpQuery, owner: first)
    }
    await viewportGate.waitUntilEntered()
    authority.removeAccount(first.id)
    await authority.drainActivePublishes(for: first.id)
    try TimelineFileCache.removeAccountDirectoryOnDisk(root: viewportRoot, account: first.id)
    viewportGate.release()
    await #expect(throws: TimelineCacheError.superseded) {
      try await vpTask.value
    }
    let remainingViewportFiles =
      (try? FileManager.default.subpathsOfDirectory(atPath: viewportRoot.path))?.filter {
        $0.hasSuffix(".viewport")
      } ?? []
    #expect(remainingViewportFiles.isEmpty)

    // 2. P2-1b: Default `credentialRevision: 0` on `saveEntityLookup` MUST be rejected once
    // `credentialAuthority` holds revision >= 1 (no 0 wildcard).
    let revAuthority = CredentialRevisionAuthority()
    let revOwner = AccountRef(id: second.id, sessionGeneration: 1)
    revAuthority.record(account: revOwner, revision: 1)
    let revRoot = dir.appendingPathComponent("rev-cache", isDirectory: true)
    let revCache = try TimelineFileCache(
      root: revRoot, policy: .standard, credentialAuthority: revAuthority)
    await revCache.synchronizeAccount(revOwner)
    let targetUser = UserIdentity(userID: "u-default-rev")
    let targetQuery = EntityLookup.userByID(targetUser).queryIdentity(account: revOwner.id)
    let ticketExplicit = try await revCache.prepareEntityWrite(query: targetQuery, owner: revOwner)
    let ticketDefault = try await revCache.prepareEntityWrite(query: targetQuery, owner: revOwner)
    revAuthority.record(account: revOwner, revision: 2)
    var rel = UserRelationship(account: revOwner.id, user: targetUser)
    rel.fields[.following] = true
    var rec = UserRecord(id: targetUser)
    rec.username = "stale_default"
    let staleArchive = TimelineArchive(
      query: targetQuery, users: [rec], relationships: [rel], fetchedAt: Date())
    await #expect(throws: TimelineCacheError.superseded) {
      _ = try await revCache.saveEntityLookup(
        relationship: rel, profileArchive: staleArchive, ticket: ticketExplicit, order: 1,
        credentialRevision: 1)
    }
    await #expect(throws: TimelineCacheError.superseded) {
      _ = try await revCache.saveEntityLookup(
        relationship: rel, profileArchive: staleArchive, ticket: ticketDefault, order: 2)
    }
    await revCache.close()
    let coldRevCache = try TimelineFileCache(root: revRoot)
    await coldRevCache.synchronizeAccount(revOwner)
    if case .hit = try await coldRevCache.read(query: targetQuery, owner: revOwner) {
      Issue.record("Default credentialRevision=0 must not publish stale archive after rotation")
    }

    // 3. Per-account publish serialization + single-instance cache root contract:
    // - An already-admitted older generation publish completes strictly BEFORE a newer generation
    //   publish under `CredentialRevisionAuthority`.
    // - Opening a second live `TimelineFileCache` on the same root throws `.rootAlreadyOpen`;
    //   closing the active instance rejects further calls on it with `.superseded` and permits a
    //   clean cold reopen.
    let sharedAuthority = CredentialRevisionAuthority()
    let oldGen = AccountRef(id: AccountID(userID: "300001"), sessionGeneration: 1)
    let newGen = AccountRef(id: oldGen.id, sessionGeneration: 2)
    sharedAuthority.record(account: oldGen, revision: 1)
    let sharedRoot = dir.appendingPathComponent("shared-publish-root", isDirectory: true)
    let oldEntered = AsyncStream<Void>.makeStream()
    let releaseOld = DispatchSemaphore(value: 0)
    defer { releaseOld.signal() }
    let completionOrder = Mutex<[String]>([])
    let oldTask = Self.startOffCooperativePool {
      try sharedAuthority.withAuthorizedSessionPublish(account: oldGen) {
        oldEntered.continuation.yield(())
        Self.waitBounded(releaseOld, label: "releaseOld")
        completionOrder.withLock { $0.append("old") }
      }
    }
    var oldIter = oldEntered.stream.makeAsyncIterator()
    _ = await oldIter.next()
    sharedAuthority.record(account: newGen, revision: 1)
    let newTask = Self.startOffCooperativePool {
      try sharedAuthority.withAuthorizedSessionPublish(account: newGen) {
        completionOrder.withLock { $0.append("new") }
      }
    }
    await Self.sleepOffCooperativePool(.milliseconds(25))
    #expect(completionOrder.withLock { $0 }.isEmpty)
    releaseOld.signal()
    try await oldTask.value
    try await newTask.value
    #expect(completionOrder.withLock { $0 } == ["old", "new"])

    let primaryCache = try TimelineFileCache(
      root: sharedRoot, policy: .standard, credentialAuthority: sharedAuthority)
    #expect(throws: TimelineCacheError.rootAlreadyOpen) {
      _ = try TimelineFileCache(
        root: sharedRoot, policy: .standard, credentialAuthority: sharedAuthority)
    }
    #expect(throws: TimelineCacheError.rootAlreadyOpen) {
      _ = try TimelineFileCache(root: sharedRoot)
    }
    let sharedUser = UserIdentity(userID: "u-shared-pub")
    let sharedQuery = EntityLookup.userByID(sharedUser).queryIdentity(account: oldGen.id)
    await primaryCache.synchronizeAccount(newGen)
    let newTicket = try await primaryCache.prepareWrite(query: sharedQuery, owner: newGen)
    var newUserRec = UserRecord(id: sharedUser)
    newUserRec.username = "new_gen_body"
    try await primaryCache.write(
      TimelineArchive(query: sharedQuery, users: [newUserRec], fetchedAt: Date()),
      ticket: newTicket)
    await #expect(throws: TimelineCacheError.superseded) {
      _ = try await primaryCache.prepareWrite(query: sharedQuery, owner: oldGen)
    }
    await primaryCache.close()
    await #expect(throws: TimelineCacheError.superseded) {
      _ = try await primaryCache.read(query: sharedQuery, owner: newGen)
    }
    let coldShared = try TimelineFileCache(root: sharedRoot)
    await coldShared.synchronizeAccount(newGen)
    if case .hit(let loaded, _) = try await coldShared.read(query: sharedQuery, owner: newGen) {
      #expect(loaded.users.first?.username == "new_gen_body")
    } else {
      Issue.record("Expected new generation archive to survive cold reopen")
    }

    // 4. Symmetric `allowTemporaryForTesting` validation rejects temporary root registration
    // when `allowTemporaryForTesting == false` without writing an unloadable manifest.
    let tempExtra = try ApplicationSupportRoot.temporaryForTesting(
      dir.appendingPathComponent("temp-extra", isDirectory: true))
    let strictManifest = dir.appendingPathComponent("strict-manifest.json")
    #expect(throws: ReceiptStoreError.corrupt) {
      _ = try AdditionalRootManifest.register(
        tempExtra, manifestURL: strictManifest, allowTemporaryForTesting: false)
    }
    #expect(!FileManager.default.fileExists(atPath: strictManifest.path))

    // 5. Registering a non-existent path WITHOUT trailing slash twice produces identical canonical
    // directory identity -> zero duplicates, identical bytes, unchanged inode.
    let dedupPrimary = try ApplicationSupportRoot.temporaryForTesting(
      dir.appendingPathComponent("dedup-primary", isDirectory: true))
    let dedupFence = DurableAccountReceipts(root: dedupPrimary)
    let dedupServiceManifest = dir.appendingPathComponent("dedup.store.roost-roots-v1.json")
    let nonexistentReceiptURL = URL(fileURLWithPath: dir.path + "/nonexistent-receipt-root")
    let nonexistentCacheURL = URL(fileURLWithPath: dir.path + "/nonexistent-cache-root")
    let dedupRoot1 = try ApplicationSupportRoot.temporaryForTesting(nonexistentReceiptURL)
    let dedupRoot2 = try ApplicationSupportRoot.temporaryForTesting(nonexistentReceiptURL)
    let dedupFenceManifest = dedupPrimary.url.appendingPathComponent("additional-roots-v1.json")
    try AdditionalRootManifest.registerTransactional(
      receiptRoot: dedupRoot1, cacheRoot: nonexistentCacheURL, durableReceipts: dedupFence,
      serviceManifestURL: dedupServiceManifest, serviceAllowTemporaryForTesting: true)
    let fenceBytes1 = try Data(contentsOf: dedupFenceManifest)
    let serviceBytes1 = try Data(contentsOf: dedupServiceManifest)
    let fenceInode1 =
      (try FileManager.default.attributesOfItem(atPath: dedupFenceManifest.path)[
        .systemFileNumber] as? NSNumber)?.uint64Value
    let serviceInode1 =
      (try FileManager.default.attributesOfItem(atPath: dedupServiceManifest.path)[
        .systemFileNumber] as? NSNumber)?.uint64Value
    try AdditionalRootManifest.registerTransactional(
      receiptRoot: dedupRoot2, cacheRoot: nonexistentCacheURL, durableReceipts: dedupFence,
      serviceManifestURL: dedupServiceManifest, serviceAllowTemporaryForTesting: true)
    #expect(try Data(contentsOf: dedupFenceManifest) == fenceBytes1)
    #expect(try Data(contentsOf: dedupServiceManifest) == serviceBytes1)
    let fenceInode2 =
      (try FileManager.default.attributesOfItem(atPath: dedupFenceManifest.path)[
        .systemFileNumber] as? NSNumber)?.uint64Value
    let serviceInode2 =
      (try FileManager.default.attributesOfItem(atPath: dedupServiceManifest.path)[
        .systemFileNumber] as? NSNumber)?.uint64Value
    #expect(fenceInode1 == fenceInode2)
    #expect(serviceInode1 == serviceInode2)

    // 6. Pre-write ContentIdentity error must NOT poison in-memory `latestViewports`.
    func makeTimelineArchive(
      query: QueryIdentity, owner: AccountRef, entryID: String, username: String
    ) throws -> TimelineArchive {
      let postID = PostIdentity(provider: owner.id.provider, postID: entryID)
      let author = UserIdentity(provider: owner.id.provider, userID: "author-\(entryID)")
      var delta = EntityDelta()
      var postPatch = PostPatch(id: postID)
      postPatch.author = .value(author)
      delta.posts = [postPatch]
      var store = EntityStore()
      try store.apply(delta, account: owner.id, order: 1)
      var userRec = UserRecord(id: author)
      userRec.username = username
      let binding = TimelineBinding(slotID: UUID(), identity: UUID(), query: query, account: owner)
      var state = TimelineState(query: query)
      state.fetchedAt = Date()
      state.entries = [
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: entryID), sortIndex: "1",
          content: .item(.post(.present(postID), repost: nil)))
      ]
      return TimelineArchive(
        snapshot: TimelineSnapshot(
          binding: binding, state: state,
          posts: store.posts(account: owner.id),
          users: [author: userRec]))
    }

    let vpInterleaveQuery = QueryIdentity(account: first.id, timeline: .home)
    let vpErrRoot = dir.appendingPathComponent("vp-prewrite-err", isDirectory: true)
    let vpErrCache = try TimelineFileCache(root: vpErrRoot)
    await vpErrCache.synchronizeAccount(first)
    let tErr1 = try await vpErrCache.prepareWrite(query: vpInterleaveQuery, owner: first)
    try await vpErrCache.write(
      try makeTimelineArchive(
        query: vpInterleaveQuery, owner: first, entryID: "entry-shared", username: "body_v1"),
      ticket: tErr1)
    try await vpErrCache.updateViewport(
      ViewportAnchor(entryID: "entry-shared", offset: 10), query: vpInterleaveQuery, owner: first)
    let snapSubpath = try #require(
      FileManager.default.subpathsOfDirectory(atPath: vpErrRoot.path).first {
        $0.hasSuffix(".snapshot")
      })
    let snapURL = vpErrRoot.appendingPathComponent(snapSubpath)
    let savedSnapBytes = try Data(contentsOf: snapURL)
    try FileManager.default.removeItem(at: snapURL)
    try FileManager.default.createDirectory(at: snapURL, withIntermediateDirectories: true)
    await #expect(throws: (any Error).self) {
      try await vpErrCache.updateViewport(
        ViewportAnchor(entryID: "entry-shared", offset: 20), query: vpInterleaveQuery, owner: first
      )
    }
    try FileManager.default.removeItem(at: snapURL)
    try savedSnapBytes.write(to: snapURL)
    if case .hit(let warmAfterErr, _) = try await vpErrCache.read(
      query: vpInterleaveQuery, owner: first)
    {
      #expect(warmAfterErr.viewport == ViewportAnchor(entryID: "entry-shared", offset: 10))
    } else {
      Issue.record("Expected warm read to retain offset 10 after pre-write viewport error")
    }

    // 7. Standalone `TimelineFileCache(root:)` (no shared authority) MUST reject omitted default
    // `credentialRevision: 0` once `recordCredentialRevision` has advanced.
    let standaloneRoot = dir.appendingPathComponent("standalone-rev", isDirectory: true)
    let standaloneCache = try TimelineFileCache(root: standaloneRoot)
    await standaloneCache.synchronizeAccount(first)
    await standaloneCache.recordCredentialRevision(1, for: first)
    let standaloneUser = UserIdentity(userID: "u-standalone-rev")
    let standaloneQuery = EntityLookup.userByID(standaloneUser).queryIdentity(account: first.id)
    let standaloneTicket = try await standaloneCache.prepareEntityWrite(
      query: standaloneQuery, owner: first)
    await standaloneCache.recordCredentialRevision(2, for: first)
    var standaloneRel = UserRelationship(account: first.id, user: standaloneUser)
    standaloneRel.fields[.following] = true
    var standaloneRec = UserRecord(id: standaloneUser)
    standaloneRec.username = "stale_standalone"
    let standaloneArch = TimelineArchive(
      query: standaloneQuery, users: [standaloneRec], relationships: [standaloneRel],
      fetchedAt: Date())
    await #expect(throws: TimelineCacheError.superseded) {
      _ = try await standaloneCache.saveEntityLookup(
        relationship: standaloneRel, profileArchive: standaloneArch, ticket: standaloneTicket,
        order: 1)
    }
    await standaloneCache.close()
    let coldStandalone = try TimelineFileCache(root: standaloneRoot)
    await coldStandalone.synchronizeAccount(first)
    if case .hit = try await coldStandalone.read(query: standaloneQuery, owner: first) {
      Issue.record("Standalone cache must reject omitted credentialRevision=0 after rotation")
    }

    // 8. Corrupt snapshot cleanup waits on the partition publish lock, AND paused cleanup for
    // removed account A NEVER blocks active account B's authority checks.
    let lockRoot = dir.appendingPathComponent("maint-corrupt-lock", isDirectory: true)
    let lockAuth = CredentialRevisionAuthority()
    let lockAcctA = AccountRef(id: AccountID(userID: "300301"), sessionGeneration: 1)
    let lockAcctB = AccountRef(id: AccountID(userID: "300302"), sessionGeneration: 1)
    lockAuth.record(account: lockAcctA, revision: 1)
    lockAuth.record(account: lockAcctB, revision: 1)
    let lockCache = try TimelineFileCache(
      root: lockRoot, policy: .standard, credentialAuthority: lockAuth)
    let partDigestA = try Data.sortedJSON(lockAcctA.id).sha256Hex
    let corruptFolder = lockRoot.appendingPathComponent("roost-timelines-v1", isDirectory: true)
      .appendingPathComponent(partDigestA, isDirectory: true)
    try FileManager.default.createDirectory(at: corruptFolder, withIntermediateDirectories: true)
    let corruptSnap = corruptFolder.appendingPathComponent(
      Data("corrupt-snap".utf8).sha256Hex + ".snapshot")
    try Data("{corrupt-bytes".utf8).write(to: corruptSnap)
    let holdEntered = AsyncStream<Void>.makeStream()
    let releaseHold = DispatchSemaphore(value: 0)
    defer { releaseHold.signal() }
    let holderTask = Self.startOffCooperativePool {
      try lockAuth.withAuthorizedSessionPublish(account: lockAcctA) {
        holdEntered.continuation.yield(())
        Self.waitBounded(releaseHold, label: "releaseHold")
      }
    }
    var holdIter = holdEntered.stream.makeAsyncIterator()
    _ = await holdIter.next()
    let corruptCleanup = Task.detached {
      try await lockCache.cleanup(force: true)
    }
    await Self.sleepOffCooperativePool(.milliseconds(40))
    #expect(FileManager.default.fileExists(atPath: corruptSnap.path))
    releaseHold.signal()
    try await holderTask.value
    let corruptResult = try await corruptCleanup.value
    #expect(corruptResult.removedFiles == 1)
    #expect(!FileManager.default.fileExists(atPath: corruptSnap.path))

    // Paused cleanup for removed account A MUST NOT block active account B's authority checks.
    lockAuth.removeAccount(lockAcctA.id)
    let cleanupEntered = AsyncStream<Void>.makeStream()
    let releaseCleanup = DispatchSemaphore(value: 0)
    defer { releaseCleanup.signal() }
    let pausedCleanup = Self.startOffCooperativePool {
      try lockAuth.withInactiveAccountDiskCleanup(account: lockAcctA.id) {
        cleanupEntered.continuation.yield(())
        Self.waitBounded(releaseCleanup, label: "releaseCleanup")
      }
    }
    var cIter = cleanupEntered.stream.makeAsyncIterator()
    _ = await cIter.next()
    #expect(lockAuth.isCurrent(account: lockAcctB, revision: 1))
    #expect(lockAuth.isSessionCurrent(account: lockAcctB))
    #expect(lockAuth.hasActiveAccount(lockAcctB.id))
    releaseCleanup.signal()
    _ = try await pausedCleanup.value
  }

  /// Guards single-instance media layout lock parity, re-login staging isolation, orphan viewport
  /// locking, and recovery-failed (`sessionGeneration == 0`) account cache expiration & eviction.
  @Test @MainActor
  func mediaStagingIsolationOrphanViewportLockAndRecoveryFailedAccountCacheEviction() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-cache-maint-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    func makeSizedArchive(
      query: QueryIdentity, owner: AccountRef, postID: String, body: String
    ) throws -> TimelineArchive {
      let post = PostIdentity(provider: owner.id.provider, postID: postID)
      let author = UserIdentity(provider: owner.id.provider, userID: owner.id.userID)
      var delta = EntityDelta()
      var patch = PostPatch(id: post)
      patch.author = .value(author)
      patch.content = .value(
        .plain(TextDocument(rawText: body, textRevision: "1", indexUnit: .utf16)))
      delta.posts = [patch]
      var store = EntityStore()
      try store.apply(delta, account: owner.id, order: 1)
      var authorRec = UserRecord(id: author)
      authorRec.username = "cache_author"
      var state = TimelineState(query: query)
      state.fetchedAt = Date()
      state.entries = [
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: postID), sortIndex: "1",
          content: .item(.post(.present(post), repost: nil)))
      ]
      let binding = TimelineBinding(slotID: UUID(), identity: UUID(), query: query, account: owner)
      return TimelineArchive(
        snapshot: TimelineSnapshot(
          binding: binding, state: state,
          posts: store.posts(account: owner.id), users: [author: authorRec]))
    }

    // 1. MediaLayoutLockStore first-seen unseen account lock parity + `.staging-*` survival
    // during `retainAccounts`.
    let mediaRoot = dir.appendingPathComponent("media-lock", isDirectory: true)
    let mediaOwner = AccountRef(id: AccountID(userID: "400103"), sessionGeneration: 1)
    let seedMedia = MediaLayoutLockStore(root: mediaRoot)
    _ = try await seedMedia.record(width: 100, height: 100, for: "seed-url", owner: mediaOwner)
    let freshAuth = CredentialRevisionAuthority()
    let mediaDigest = try Data.sortedJSON(mediaOwner.id).sha256Hex
    let cleanupEntered = AsyncStream<Void>.makeStream()
    let releaseMediaCleanup = DispatchSemaphore(value: 0)
    defer { releaseMediaCleanup.signal() }
    let mediaOrder = Mutex<[String]>([])
    let pausedMediaSweep = Self.startOffCooperativePool {
      try freshAuth.withInactivePartitionDigestCleanup(
        partitionDigest: mediaDigest,
        digestOf: { (try? Data.sortedJSON($0).sha256Hex) ?? $0.storageKey },
        operation: {
          cleanupEntered.continuation.yield(())
          Self.waitBounded(releaseMediaCleanup, label: "releaseMediaCleanup")
          mediaOrder.withLock { $0.append("sweep") }
        })
    }
    var mIter = cleanupEntered.stream.makeAsyncIterator()
    _ = await mIter.next()
    freshAuth.record(account: mediaOwner, revision: 1)
    let liveMedia = MediaLayoutLockStore(root: mediaRoot, credentialAuthority: freshAuth)
    let recordTask = Task.detached {
      _ = try await liveMedia.record(width: 160, height: 90, for: "new-url", owner: mediaOwner)
      // The coalesced write takes the publish lock, so it waits for the paused sweep.
      await liveMedia.flush()
      mediaOrder.withLock { $0.append("record") }
    }
    await Self.sleepOffCooperativePool(.milliseconds(30))
    #expect(mediaOrder.withLock { $0 }.isEmpty)
    releaseMediaCleanup.signal()
    _ = try await pausedMediaSweep.value
    try await recordTask.value
    #expect(mediaOrder.withLock { $0 } == ["sweep", "record"])
    let stagingDir = mediaRoot.appendingPathComponent(
      "roost-media-layout-v1/.staging-active", isDirectory: true)
    try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
    try await liveMedia.retainAccounts([mediaOwner.id])
    #expect(FileManager.default.fileExists(atPath: stagingDir.path))

    // 2. Re-login `TimelineFileCache.write` on the single live cache instance stages outside
    // `<digest(A)>` so a paused old `withInactiveAccountDiskCleanup` cannot delete its staged file.
    let reloginRoot = dir.appendingPathComponent("relogin-stage", isDirectory: true)
    let reloginAuth = CredentialRevisionAuthority()
    let reloginOld = AccountRef(id: AccountID(userID: "400104"), sessionGeneration: 1)
    let reloginNew = AccountRef(id: reloginOld.id, sessionGeneration: 2)
    reloginAuth.record(account: reloginOld, revision: 1)
    let reloginCache = try TimelineFileCache(
      root: reloginRoot, policy: .standard, credentialAuthority: reloginAuth)
    await reloginCache.synchronizeAccount(reloginOld)
    let rQuery = QueryIdentity(account: reloginOld.id, timeline: .home)
    let rT1 = try await reloginCache.prepareWrite(query: rQuery, owner: reloginOld)
    try await reloginCache.write(
      try makeSizedArchive(query: rQuery, owner: reloginOld, postID: "old1", body: "OLD_BODY"),
      ticket: rT1)
    reloginAuth.removeAccount(reloginOld.id)
    let oldCleanEntered = AsyncStream<Void>.makeStream()
    let releaseOldClean = DispatchSemaphore(value: 0)
    defer { releaseOldClean.signal() }
    let oldCleanTask = Self.startOffCooperativePool {
      try reloginAuth.withInactiveAccountDiskCleanup(account: reloginOld.id) {
        oldCleanEntered.continuation.yield(())
        Self.waitBounded(releaseOldClean, label: "releaseOldClean")
        try TimelineFileCache.removeAccountDirectoryOnDisk(
          root: reloginRoot, account: reloginOld.id)
      }
    }
    var ocIter = oldCleanEntered.stream.makeAsyncIterator()
    _ = await ocIter.next()
    reloginAuth.record(account: reloginNew, revision: 1)
    await reloginCache.synchronizeAccount(reloginNew)
    let rT2 = try await reloginCache.prepareWrite(query: rQuery, owner: reloginNew)
    let newWriteTask = Task.detached {
      try await reloginCache.write(
        try makeSizedArchive(query: rQuery, owner: reloginNew, postID: "new1", body: "NEW_BODY"),
        ticket: rT2)
    }
    await Self.sleepOffCooperativePool(.milliseconds(30))
    releaseOldClean.signal()
    _ = try await oldCleanTask.value
    try await newWriteTask.value
    await reloginCache.close()
    let coldRelogin = try TimelineFileCache(root: reloginRoot)
    await coldRelogin.synchronizeAccount(reloginNew)
    if case .hit(let loadedNew, _) = try await coldRelogin.read(query: rQuery, owner: reloginNew) {
      #expect(loadedNew.posts.contains(where: { $0.post.id.postID == "new1" }))
    } else {
      Issue.record("New session write staged during old cleanup must succeed and hit cold")
    }

    // 3. Orphan `.viewport` cleanup waits on the partition publish lock.
    let orphanRoot = dir.appendingPathComponent("orphan-vp", isDirectory: true)
    let orphanAuth = CredentialRevisionAuthority()
    let orphanOwner = AccountRef(id: AccountID(userID: "400105"), sessionGeneration: 1)
    orphanAuth.record(account: orphanOwner, revision: 1)
    let orphanCache = try TimelineFileCache(
      root: orphanRoot, policy: .standard, credentialAuthority: orphanAuth)
    let orphanDigest = try Data.sortedJSON(orphanOwner.id).sha256Hex
    let orphanFolder = orphanRoot.appendingPathComponent("roost-timelines-v1", isDirectory: true)
      .appendingPathComponent(orphanDigest, isDirectory: true)
    try FileManager.default.createDirectory(at: orphanFolder, withIntermediateDirectories: true)
    let orphanVp = orphanFolder.appendingPathComponent(
      Data("orphan-vp".utf8).sha256Hex + ".viewport")
    try Data("{}".utf8).write(to: orphanVp)
    let orpEntered = AsyncStream<Void>.makeStream()
    let releaseOrp = DispatchSemaphore(value: 0)
    defer { releaseOrp.signal() }
    let orpHolder = Self.startOffCooperativePool {
      try orphanAuth.withAuthorizedSessionPublish(account: orphanOwner) {
        orpEntered.continuation.yield(())
        Self.waitBounded(releaseOrp, label: "releaseOrp")
      }
    }
    var orpIter = orpEntered.stream.makeAsyncIterator()
    _ = await orpIter.next()
    let orpCleanup = Task.detached {
      try await orphanCache.cleanup(force: true)
    }
    await Self.sleepOffCooperativePool(.milliseconds(30))
    #expect(FileManager.default.fileExists(atPath: orphanVp.path))
    releaseOrp.signal()
    try await orpHolder.value
    _ = try await orpCleanup.value
    #expect(!FileManager.default.fileExists(atPath: orphanVp.path))

    // 4. Recovery-failed (`sessionGeneration == 0`, unregistered in fresh authority) account pages
    // MUST still expire past 60 days AND be evicted under byte capacity rather than squeezing out
    // healthy accounts' offline caches.
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    let failedAccount = AccountRef(id: AccountID(userID: "400201"), sessionGeneration: 1)
    let healthyAccount = AccountRef(id: AccountID(userID: "400202"), sessionGeneration: 1)

    // 4a. 61-day expiration for recovery-failed account.
    let expireRoot = dir.appendingPathComponent("gen0-expire", isDirectory: true)
    let seedAuth1 = CredentialRevisionAuthority()
    seedAuth1.record(account: failedAccount, revision: 1)
    let seedCache1 = try TimelineFileCache(
      root: expireRoot, policy: .standard, credentialAuthority: seedAuth1)
    await seedCache1.synchronizeAccount(failedAccount)
    let expireQuery = QueryIdentity(account: failedAccount.id, timeline: .home)
    let eTicket = try await seedCache1.prepareWrite(query: expireQuery, owner: failedAccount)
    try await seedCache1.write(
      try makeSizedArchive(
        query: expireQuery, owner: failedAccount, postID: "exp-1", body: "EXPIRED_BODY"),
      ticket: eTicket, now: t0)
    await seedCache1.close()

    // Cold launch where `failedAccount` failed credential recovery (not registered -> gen 0).
    let coldAuth1 = CredentialRevisionAuthority()
    let coldCache1 = try TimelineFileCache(
      root: expireRoot, policy: .standard, credentialAuthority: coldAuth1)
    let expireResult = try await coldCache1.cleanup(
      now: t0.addingTimeInterval(61 * 86_400), force: true)
    #expect(expireResult.removedFiles == 1)

    // 4b. Byte-budget eviction: older recovery-failed account page is evicted before healthy page.
    let budgetRoot = dir.appendingPathComponent("gen0-budget", isDirectory: true)
    let seedAuth2 = CredentialRevisionAuthority()
    seedAuth2.record(account: failedAccount, revision: 1)
    seedAuth2.record(account: healthyAccount, revision: 1)
    let seedCache2 = try TimelineFileCache(
      root: budgetRoot, policy: .standard, credentialAuthority: seedAuth2)
    await seedCache2.synchronizeAccount(failedAccount)
    await seedCache2.synchronizeAccount(healthyAccount)
    let failedQuery = QueryIdentity(account: failedAccount.id, timeline: .home)
    let healthyQuery = QueryIdentity(account: healthyAccount.id, timeline: .home)
    let fTicket = try await seedCache2.prepareWrite(query: failedQuery, owner: failedAccount)
    try await seedCache2.write(
      try makeSizedArchive(
        query: failedQuery, owner: failedAccount, postID: "fail-big",
        body: String(repeating: "A", count: 3500)),
      ticket: fTicket, now: t0)
    let hTicket = try await seedCache2.prepareWrite(query: healthyQuery, owner: healthyAccount)
    try await seedCache2.write(
      try makeSizedArchive(
        query: healthyQuery, owner: healthyAccount, postID: "healthy-keep", body: "HEALTHY_PAGE"),
      ticket: hTicket, now: t0.addingTimeInterval(10))
    await seedCache2.close()

    // Cold launch: only `healthyAccount` recovers; `failedAccount` has sessionGeneration == 0.
    let coldAuth2 = CredentialRevisionAuthority()
    coldAuth2.record(account: healthyAccount, revision: 1)
    let tightBudgetPolicy = TimelineCachePolicy(
      readFreshness: 300, retention: 60 * 86_400, cleanupInterval: 0, byteCapacity: 3000,
      maximumEntryBytes: 65_536, memoryEntries: 8)
    let coldCache2 = try TimelineFileCache(
      root: budgetRoot, policy: tightBudgetPolicy, credentialAuthority: coldAuth2)
    await coldCache2.synchronizeAccount(healthyAccount)
    let budgetResult = try await coldCache2.cleanup(now: t0.addingTimeInterval(20), force: true)
    #expect(budgetResult.removedFiles == 1)
    if case .hit(let healthyLoaded, _) = try await coldCache2.read(
      query: healthyQuery, owner: healthyAccount, now: t0.addingTimeInterval(20))
    {
      #expect(healthyLoaded.posts.contains(where: { $0.post.id.postID == "healthy-keep" }))
    } else {
      Issue.record("Healthy account's newer page must survive over-budget eviction of gen-0 page")
    }
  }
}
