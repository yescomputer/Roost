import Foundation
import RoostCredentials
import RoostIdentity
import Testing

private actor EphemeralPINSecrets: SecretStore {
  private var values: [SecretKey: Data] = [:]
  nonisolated var supportsAtomicCommitBarrier: Bool { true }
  func read(_ key: SecretKey) -> Data? { values[key] }
  func replace(_ key: SecretKey, expected: Data?, value: Data?) throws {
    try replace(key, expected: expected, value: value) { perform in try perform() }
  }
  func replace(
    _ key: SecretKey, expected: Data?, value: Data?,
    commitBarrier: @Sendable (() throws -> Void) throws -> Void
  ) throws {
    try commitBarrier {
      guard values[key] == expected else { throw SecretStoreError.changed }
      values[key] = value
    }
  }
  func forceRaw(_ key: SecretKey, data: Data) { values[key] = data }
}

struct ChatPINStoreTests {
  private let first = AccountID(userID: "100001")
  private let second = AccountID(userID: "100002")

  @Test func validationRejectsShortOversizedWhitespaceAndControlCharacters() throws {
    #expect(try ChatPINStore.validate(" 123456 ") == "123456")
    for invalid in [
      "", "123", "12 34", "12\n34", "12\u{0000}34", String(repeating: "9", count: 65),
    ] {
      #expect(throws: ChatPINError.invalidPIN) {
        try ChatPINStore.validate(invalid)
      }
    }
  }

  @Test func saveReadClearAndAccountRetentionStayIsolatedAndRejectCorruptPayloads() async throws {
    let secrets = EphemeralPINSecrets()
    let store = ChatPINStore(store: secrets)
    #expect(try await store.read(first) == nil)
    try await store.save("482910", for: first)
    try await store.save("998877", for: second)
    #expect(try await store.read(first) == "482910")
    #expect(try await store.read(second) == "998877")

    await store.retainAccounts([first], previous: [first, second])
    #expect(try await store.read(first) == "482910")
    #expect(try await store.read(second) == nil)

    try await store.clear(first)
    #expect(try await store.read(first) == nil)

    let pinContext = try #require(UUID(uuidString: "00000000-0000-4000-8000-00000000C4A7"))
    let key = SecretKey(account: first, audience: .xchat, mode: .bearerToken, contextID: pinContext)
    await secrets.forceRaw(key, data: Data("bad pin".utf8))
    await #expect(throws: ChatPINError.corrupt) {
      _ = try await store.read(first)
    }
  }

  /// Guards R8: an older generation suspended on `SecretStore.read` inside `save(_:for:)` must
  /// never overwrite a newer generation's PIN or recreate a PIN after account removal, and an
  /// older generation's conditional `clear(for:ifMatching:)` cannot delete a newer generation's
  /// identical PIN.
  @Test func staleGenerationSaveAndClearNeverOverwriteNewerGenerationOrRemoval() async throws {
    actor PausingPINSecrets: SecretStore {
      private var values: [SecretKey: Data] = [:]
      private var pauseNextRead = false
      let readEntered = AsyncStream<Void>.makeStream()
      private var readContinuation: CheckedContinuation<Void, Never>?
      private var readReleased = false

      func pauseOnceOnRead() {
        pauseNextRead = true
        readReleased = false
      }

      func releaseRead() {
        readReleased = true
        readContinuation?.resume()
        readContinuation = nil
      }

      func read(_ key: SecretKey) async throws -> Data? {
        if pauseNextRead {
          pauseNextRead = false
          readEntered.continuation.yield(())
          if !readReleased {
            await withCheckedContinuation { readContinuation = $0 }
          }
        }
        return values[key]
      }

      nonisolated var supportsAtomicCommitBarrier: Bool { true }

      func replace(_ key: SecretKey, expected: Data?, value: Data?) async throws {
        try await replace(key, expected: expected, value: value) { perform in try perform() }
      }

      func replace(
        _ key: SecretKey, expected: Data?, value: Data?,
        commitBarrier: @Sendable (() throws -> Void) throws -> Void
      ) async throws {
        try commitBarrier {
          guard values[key] == expected else { throw SecretStoreError.changed }
          values[key] = value
        }
      }
    }

    let secrets = PausingPINSecrets()
    let store = ChatPINStore(store: secrets)
    let gen1 = AccountRef(id: first, sessionGeneration: 1)
    let gen2 = AccountRef(id: first, sessionGeneration: 2)
    store.synchronize([gen1], revision: 1)

    // Pause gen1's save inside SecretStore.read.
    await secrets.pauseOnceOnRead()
    let staleSave = Task { try await store.save("111111", for: gen1) }
    var iter = secrets.readEntered.stream.makeAsyncIterator()
    _ = await iter.next()

    // Rotate to gen2 and start gen2's save "222222" concurrently (serialized behind gen1's lock).
    store.synchronize([gen2], revision: 2)
    let gen2Save = Task { try await store.save("222222", for: gen2) }
    try await Task.sleep(for: .milliseconds(20))

    // Release gen1's paused read: gen1 fails as superseded before replace, and gen2 writes "222222".
    await secrets.releaseRead()
    await #expect(throws: OwnershipError.superseded) {
      try await staleSave.value
    }
    try await gen2Save.value
    #expect(try await store.read(first) == "222222")

    // Even when gen1 tries conditional clear with the identical PIN "222222", gen2's PIN survives.
    await #expect(throws: OwnershipError.superseded) {
      try await store.clear(for: gen1, ifMatching: "222222")
    }
    #expect(try await store.read(first) == "222222")

    // Pause gen2's save, then beginRemoval + drainAndClear -> gen2 cannot resurrect the removed PIN.
    await secrets.pauseOnceOnRead()
    let removingSave = Task { try await store.save("333333", for: gen2) }
    _ = await iter.next()

    store.beginRemoval(first)
    let removalClear = Task { try await store.drainAndClear(first) }
    try await Task.sleep(for: .milliseconds(20))

    await secrets.releaseRead()
    await #expect(throws: OwnershipError.superseded) {
      try await removingSave.value
    }
    try await removalClear.value
    #expect(try await store.read(first) == nil)

    // R8 Nit: passing two generations of the same AccountID in Set<AccountRef> never crashes
    // and admits the highest generation cleanly.
    let gen3 = AccountRef(id: first, sessionGeneration: 3)
    let gen4 = AccountRef(id: first, sessionGeneration: 4)
    store.synchronize([gen3, gen4], revision: 3)
    try await store.save("444444", for: gen4)
    #expect(try await store.read(first) == "444444")
    await #expect(throws: OwnershipError.superseded) {
      try await store.save("333333", for: gen3)
    }
    #expect(try await store.read(first) == "444444")
  }

  /// Guards R8 P2: pausing right inside physical `SecretStore.replace` serializes `drainAndClear`
  /// and newer generation writes behind the physical commit so removal always ends with `nil` and
  /// newer generations always win even when slots start empty or share identical bytes.
  @Test func physicalReplaceSerializationPreventsCrossActorPINResurrection() async throws {
    actor PausingReplaceSecrets: SecretStore {
      private var values: [SecretKey: Data] = [:]
      private var pauseOnReplaceIndex: Int?
      private var replaceCallCount = 0
      private var failNextReplaceAfterPause = false
      let replaceEntered = AsyncStream<Void>.makeStream()
      private var replaceContinuation: CheckedContinuation<Void, Never>?
      private var replaceReleased = false

      func pauseOnceOnReplace(atIndex index: Int = 1, failNextReplace: Bool = false) {
        pauseOnReplaceIndex = index
        replaceCallCount = 0
        failNextReplaceAfterPause = failNextReplace
        replaceReleased = false
      }

      func releaseReplace() {
        replaceReleased = true
        replaceContinuation?.resume()
        replaceContinuation = nil
      }

      func forceRaw(_ key: SecretKey, data: Data) { values[key] = data }

      nonisolated var supportsAtomicCommitBarrier: Bool { true }

      func read(_ key: SecretKey) async throws -> Data? { values[key] }

      func replace(_ key: SecretKey, expected: Data?, value: Data?) async throws {
        try await replace(key, expected: expected, value: value) { perform in try perform() }
      }

      func replace(
        _ key: SecretKey, expected: Data?, value: Data?,
        commitBarrier: @Sendable (() throws -> Void) throws -> Void
      ) async throws {
        replaceCallCount += 1
        if let target = pauseOnReplaceIndex, replaceCallCount == target {
          pauseOnReplaceIndex = nil
          replaceEntered.continuation.yield(())
          if !replaceReleased {
            await withCheckedContinuation { replaceContinuation = $0 }
          }
        }
        try commitBarrier {
          if failNextReplaceAfterPause && pauseOnReplaceIndex == nil {
            failNextReplaceAfterPause = false
            throw SecretStoreError.system(-25308)
          }
          guard values[key] == expected else { throw SecretStoreError.changed }
          values[key] = value
        }
      }
    }

    let secrets = PausingReplaceSecrets()
    let store = ChatPINStore(store: secrets)
    let gen1 = AccountRef(id: first, sessionGeneration: 1)
    store.synchronize([gen1], revision: 1)

    // Pause gen1's save right inside physical replace on an initially-empty slot.
    await secrets.pauseOnceOnReplace()
    let inFlightSave = Task { try await store.save("111111", for: gen1) }
    var iter = secrets.replaceEntered.stream.makeAsyncIterator()
    _ = await iter.next()

    // Start drainAndClear while gen1 is inside physical replace: drainAndClear waits for gen1's
    // replace to finish and then wipes the slot to nil.
    let removalClear = Task { try await store.drainAndClear(first) }
    try await Task.sleep(for: .milliseconds(25))
    await secrets.releaseReplace()
    _ = try? await inFlightSave.value
    try await removalClear.value
    #expect(try await store.read(first) == nil)

    // R8 P2: generation-only rotation (gen2 without calling gen2.save) while gen1 is paused inside
    // physical replace MUST compensate under the lock and leave the slot nil while rejecting gen1.
    let gen2 = AccountRef(id: first, sessionGeneration: 2)
    let gen3 = AccountRef(id: first, sessionGeneration: 3)
    store.synchronize([gen2], revision: 2)
    await secrets.pauseOnceOnReplace()
    let gen2StaleSave = Task { try await store.save("222222", for: gen2) }
    _ = await iter.next()

    store.synchronize([gen3], revision: 3)
    await secrets.releaseReplace()
    await #expect(throws: OwnershipError.superseded) {
      try await gen2StaleSave.value
    }
    #expect(try await store.read(first) == nil)

    // And conditional clear paused inside physical replace compensates if generation advances.
    try await store.save("333333", for: gen3)
    let gen4 = AccountRef(id: first, sessionGeneration: 4)
    await secrets.pauseOnceOnReplace()
    let gen3StaleClear = Task { try await store.clear(for: gen3, ifMatching: "333333") }
    _ = await iter.next()
    store.synchronize([gen4], revision: 4)
    await secrets.releaseReplace()
    await #expect(throws: OwnershipError.superseded) {
      try await gen3StaleClear.value
    }
    #expect(try await store.read(first) == "333333")

    // R8 P2: With the atomic commit barrier, rotating gen4 -> gen5 while paused before the
    // commit barrier rejects gen4 with `OwnershipError.superseded` without executing a single
    // storage write — even if storage is also faulted!
    try await store.clear(first)
    let gen5 = AccountRef(id: first, sessionGeneration: 5)
    await secrets.pauseOnceOnReplace(failNextReplace: true)
    let faultedSave = Task { try await store.save("444444", for: gen4) }
    _ = await iter.next()
    store.synchronize([gen5], revision: 5)
    await secrets.releaseReplace()
    await #expect(throws: OwnershipError.superseded) {
      try await faultedSave.value
    }
    #expect(try await store.read(first) == nil)
    let reopenedStore = ChatPINStore(store: secrets)
    #expect(try await reopenedStore.read(first) == nil)

    // Clear the unconsumed storage fault before proceeding to format checks (proving the atomic
    // commit barrier rejected gen4 BEFORE ever touching storage!).
    await secrets.pauseOnceOnReplace(atIndex: 99, failNextReplace: false)

    // P2-6: Valid legacy PIN beginning with `{` MUST NOT be treated as corrupt or deleted by
    // `clearIfCorrupt`, whereas a truncated magic-prefixed envelope IS corrupt and cleared.
    let gen6 = AccountRef(id: first, sessionGeneration: 6)
    store.synchronize([gen6], revision: 6)
    let pinContext = try #require(UUID(uuidString: "00000000-0000-4000-8000-00000000C4A7"))
    let key = SecretKey(account: first, audience: .xchat, mode: .bearerToken, contextID: pinContext)
    await secrets.forceRaw(key, data: Data("{1234}".utf8))
    #expect(try await store.read(first) == "{1234}")
    try await store.clearIfCorrupt(for: gen6)
    #expect(try await store.read(first) == "{1234}")

    await secrets.forceRaw(key, data: Data("\u{0000}ROOSTPIN1\u{0000}{truncated".utf8))
    await #expect(throws: ChatPINError.corrupt) {
      _ = try await store.read(first)
    }
    try await store.clearIfCorrupt(for: gen6)
    #expect(try await store.read(first) == nil)
  }

  /// Verifies the supported PIN storage formats:
  /// - Every valid raw PIN accepted by `save(_:for: AccountID)` (including JSON-shaped strings and
  ///   64-byte multi-byte UTF-8 strings) round-trips verbatim and survives `clearIfCorrupt`.
  /// - Shipped raw UTF-8 slots of those shapes decode verbatim and survive `clearIfCorrupt`.
  /// - `save(_:for: owner)` writes the magic-prefixed `ROOSTPIN1` envelope without embedding any
  ///   previous PIN, and matching conditional clear removes the slot.
  /// - Corrupt magic-prefixed envelopes throw `.corrupt` and clear via `clearIfCorrupt`.
  @Test func rawUTF8PINFormatAndMagicEnvelopeRoundTrip() async throws {
    let secrets = EphemeralPINSecrets()
    let store = ChatPINStore(store: secrets)
    let owner = AccountRef(id: first, sessionGeneration: 1)
    let pinContext = try #require(UUID(uuidString: "00000000-0000-4000-8000-00000000C4A7"))
    let key = SecretKey(account: first, audience: .xchat, mode: .bearerToken, contextID: pinContext)

    let raw45 = #"{"version":1,"pin":"1","sessionGeneration":1}"#
    let raw48 = #"{"version":1,"pin":"1234","sessionGeneration":1}"#
    let raw64UTF8 = "{" + String(repeating: "中", count: 20) + "ab}"
    #expect(raw45.utf8.count == 45)
    #expect(raw48.utf8.count == 48)
    #expect(raw64UTF8.utf8.count == 64)
    try await store.save(raw45, for: first)
    #expect(try await store.read(first) == raw45)
    try await store.save(raw48, for: first)
    #expect(try await store.read(first) == raw48)
    try await store.save(raw64UTF8, for: first)
    #expect(try await store.read(first) == raw64UTF8)

    // Shipped raw UTF-8 slots of those exact shapes also decode verbatim and survive cleanup.
    store.synchronize([owner], revision: 1)
    for raw in [raw45, raw48, raw64UTF8, "{1234}"] {
      await secrets.forceRaw(key, data: Data(raw.utf8))
      #expect(try await store.read(first) == raw)
      try await store.clearIfCorrupt(for: owner)
      #expect(try await store.read(first) == raw)
    }

    // Re-saving overwrites with the magic-prefixed envelope without embedding the prior PIN.
    try await store.save("123456", for: owner)
    #expect(try await store.read(first) == "123456")
    let migratedBytes = try #require(await secrets.read(key))
    #expect(migratedBytes.starts(with: Data("\u{0000}ROOSTPIN1\u{0000}".utf8)))
    #expect(migratedBytes.range(of: Data("{1234}".utf8)) == nil)
    try await store.clear(for: owner, ifMatching: "123456")
    #expect(await secrets.read(key) == nil)

    // Corrupt magic-prefixed envelope throws `.corrupt` and clears on `clearIfCorrupt`.
    await secrets.forceRaw(key, data: Data("\u{0000}ROOSTPIN1\u{0000}{corrupt".utf8))
    await #expect(throws: ChatPINError.corrupt) {
      _ = try await store.read(first)
    }
    try await store.clearIfCorrupt(for: owner)
    #expect(try await store.read(first) == nil)
  }

  /// Guards Round 10 P2-5: owner-gated PIN mutations (`save`, conditional `clear`, `clearIfCorrupt`)
  /// reject non-atomic `SecretStore` implementations (`supportsAtomicCommitBarrier == false`)
  /// immediately with `SecretStoreError.atomicCommitUnsupported` BEFORE modifying any slot bytes.
  @Test func nonAtomicSecretStoreIsRejectedBeforeMutatingExistingOrEmptySlot() async throws {
    actor NonAtomicSecrets: SecretStore {
      private var values: [SecretKey: Data] = [:]
      private(set) var replaceCalls = 0
      func read(_ key: SecretKey) -> Data? { values[key] }
      func replace(_ key: SecretKey, expected: Data?, value: Data?) throws {
        replaceCalls += 1
        guard values[key] == expected else { throw SecretStoreError.changed }
        values[key] = value
      }
      func forceRaw(_ key: SecretKey, data: Data) { values[key] = data }
    }

    let pinContext = try #require(UUID(uuidString: "00000000-0000-4000-8000-00000000C4A7"))
    let key = SecretKey(account: first, audience: .xchat, mode: .bearerToken, contextID: pinContext)
    let owner = AccountRef(id: first, sessionGeneration: 1)

    // Empty slot: owner-gated save fails with `atomicCommitUnsupported` and executes 0 writes.
    let emptySecrets = NonAtomicSecrets()
    let emptyStore = ChatPINStore(store: emptySecrets)
    emptyStore.synchronize([owner], revision: 1)
    await #expect(throws: SecretStoreError.atomicCommitUnsupported) {
      try await emptyStore.save("555555", for: owner)
    }
    #expect(await emptySecrets.replaceCalls == 0)
    #expect(try await emptyStore.read(first) == nil)

    // Existing valid slot (`"000000"`): owner-gated save, conditional clear, and clearIfCorrupt
    // all fail immediately with `atomicCommitUnsupported`, leaving `"000000"` untouched on reopen.
    let populatedSecrets = NonAtomicSecrets()
    await populatedSecrets.forceRaw(key, data: Data("000000".utf8))
    let populatedStore = ChatPINStore(store: populatedSecrets)
    populatedStore.synchronize([owner], revision: 1)
    await #expect(throws: SecretStoreError.atomicCommitUnsupported) {
      try await populatedStore.save("555555", for: owner)
    }
    await #expect(throws: SecretStoreError.atomicCommitUnsupported) {
      try await populatedStore.clear(for: owner, ifMatching: "000000")
    }
    await #expect(throws: SecretStoreError.atomicCommitUnsupported) {
      try await populatedStore.clearIfCorrupt(for: owner)
    }
    #expect(await populatedSecrets.replaceCalls == 0)
    #expect(try await ChatPINStore(store: populatedSecrets).read(first) == "000000")
  }

  /// Guards Round 9 P2-5: atomic commit-barrier `SecretStore` (matching production `KeychainStore`
  /// and `SyntheticChatSecretStore`) guarantees that rotating generation before the commit barrier
  /// + continuous write outage + immediate process exit (ZERO calls on old store after recovery)
  /// NEVER adopts a rejected candidate AND NEVER deletes a valid prior PIN on conditional clear.
  @Test func atomicCommitBarrierPreventsReopenAdoptionEvenAfterImmediateProcessExit() async throws {
    actor AtomicBarrierFileSecrets: SecretStore {
      private let dir: URL
      private var pauseBeforeBarrier = false
      private var failAllReplaces = false
      let entered = AsyncStream<Void>.makeStream()
      private var continuation: CheckedContinuation<Void, Never>?
      private var released = false

      init(dir: URL) { self.dir = dir }

      nonisolated var supportsAtomicCommitBarrier: Bool { true }

      func armPauseBeforeBarrier() {
        pauseBeforeBarrier = true
        released = false
      }

      func setContinuousOutage(_ enabled: Bool) {
        failAllReplaces = enabled
      }

      func release() {
        released = true
        continuation?.resume()
        continuation = nil
      }

      private func fileURL(for key: SecretKey) -> URL {
        let name =
          "\(key.account.userID)-\(key.audience.rawValue)-\(key.mode.rawValue)-\(key.contextID?.uuidString ?? "none").bin"
        return dir.appendingPathComponent(name)
      }

      func read(_ key: SecretKey) throws -> Data? {
        let url = fileURL(for: key)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
      }

      func replace(_ key: SecretKey, expected: Data?, value: Data?) async throws {
        try await replace(key, expected: expected, value: value) { perform in try perform() }
      }

      func replace(
        _ key: SecretKey, expected: Data?, value: Data?,
        commitBarrier: @Sendable (() throws -> Void) throws -> Void
      ) async throws {
        try Task.checkCancellation()
        if pauseBeforeBarrier {
          pauseBeforeBarrier = false
          entered.continuation.yield(())
          if !released {
            await withCheckedContinuation { continuation = $0 }
          }
        }
        try commitBarrier {
          if failAllReplaces { throw SecretStoreError.system(-25308) }
          let url = fileURL(for: key)
          let current =
            FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
          guard current == expected else { throw SecretStoreError.changed }
          if let value {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try value.write(to: url, options: .atomic)
          } else if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
          }
        }
      }
    }

    let base = FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-r10-pin-atomic-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: base) }
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

    for (idx, priorPIN) in ([nil as String?, "000000"]).enumerated() {
      let slotDir = base.appendingPathComponent("case-\(idx)", isDirectory: true)
      let secrets = AtomicBarrierFileSecrets(dir: slotDir)
      let g1 = AccountRef(id: first, sessionGeneration: 1)
      let g2 = AccountRef(id: first, sessionGeneration: 2)
      do {
        let oldProcessStore = ChatPINStore(store: secrets)
        oldProcessStore.synchronize([g1], revision: 1)
        if let priorPIN {
          try await oldProcessStore.save(priorPIN, for: g1)
        }
        await secrets.armPauseBeforeBarrier()
        let saveTask = Task { try await oldProcessStore.save("555555", for: g1) }
        var iter = secrets.entered.stream.makeAsyncIterator()
        _ = await iter.next()
        oldProcessStore.synchronize([g2], revision: 2)
        await secrets.setContinuousOutage(true)
        await secrets.release()
        await #expect(throws: OwnershipError.superseded) {
          try await saveTask.value
        }
        #expect(try await oldProcessStore.read(first) == priorPIN)
      }
      // Old process exited without any post-recovery call; storage recovers and brand-new process opens!
      let freshSecrets = AtomicBarrierFileSecrets(dir: slotDir)
      let newProcessStore = ChatPINStore(store: freshSecrets)
      newProcessStore.synchronize([g2], revision: 2)
      #expect(try await newProcessStore.read(first) == priorPIN)
      try await newProcessStore.save("666666", for: g2)
      #expect(try await newProcessStore.read(first) == "666666")
    }

    // Conditional clear with atomic commit barrier: rotated before barrier + outage + immediate
    // exit preserves `"000000"` on brand-new process reopen.
    let clearDir = base.appendingPathComponent("case-clear", isDirectory: true)
    let clearSecrets = AtomicBarrierFileSecrets(dir: clearDir)
    let g1 = AccountRef(id: first, sessionGeneration: 1)
    let g2 = AccountRef(id: first, sessionGeneration: 2)
    do {
      let oldStore = ChatPINStore(store: clearSecrets)
      oldStore.synchronize([g1], revision: 1)
      try await oldStore.save("000000", for: g1)
      await clearSecrets.armPauseBeforeBarrier()
      let clearTask = Task { try await oldStore.clear(for: g1, ifMatching: "000000") }
      var iter = clearSecrets.entered.stream.makeAsyncIterator()
      _ = await iter.next()
      oldStore.synchronize([g2], revision: 2)
      await clearSecrets.setContinuousOutage(true)
      await clearSecrets.release()
      await #expect(throws: OwnershipError.superseded) {
        try await clearTask.value
      }
    }
    let freshClearStore = ChatPINStore(store: AtomicBarrierFileSecrets(dir: clearDir))
    freshClearStore.synchronize([g2], revision: 2)
    #expect(try await freshClearStore.read(first) == "000000")
    try await freshClearStore.save("777777", for: g2)
    #expect(try await freshClearStore.read(first) == "777777")
  }
}
