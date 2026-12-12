import Foundation
import Observation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostPersistence
import RoostTestSupport
import RoostText
import Synchronization
import Testing

@testable import RoostUI

@Suite(.serialized, .timeLimit(.minutes(1)))
@MainActor struct ThreadComposerOffMainLengthTests {
  private final class MeasurementGate: Sendable {
    let entered = TestSuspension()
    let hold = TestSuspension()
    let exited = TestSuspension()

    func enterAndWait() async {
      entered.release()
      try? await hold.wait()
    }

    func markExited() { exited.release() }
    func waitUntilEntered() async { try? await entered.wait() }
    func waitUntilExited() async { try? await exited.wait() }
    func release() { hold.release() }
  }

  private final class LengthProbe: Sendable {
    struct Call: Sendable {
      let text: String
      let ranOnMainThread: Bool
    }

    private struct State: Sendable {
      var gate: MeasurementGate?
      var calls: [Call] = []
      var inFlight = 0
      var maxConcurrent = 0
    }

    private let state = Mutex(State())

    var calls: [Call] { state.withLock { $0.calls } }
    var inFlight: Int { state.withLock { $0.inFlight } }
    var maxConcurrent: Int { state.withLock { $0.maxConcurrent } }

    func armGate(_ gate: MeasurementGate?) {
      state.withLock { $0.gate = gate }
    }

    private func onMainThread() -> Bool { Thread.isMainThread }
    func measure(_ text: String) async -> Int {
      let onMain = onMainThread()
      let gate = state.withLock { s -> MeasurementGate? in
        s.calls.append(Call(text: text, ranOnMainThread: onMain))
        s.inFlight += 1
        if s.inFlight > s.maxConcurrent { s.maxConcurrent = s.inFlight }
        let pending = s.gate
        s.gate = nil
        return pending
      }
      await gate?.enterAndWait()
      let result = PostLength.remaining(text)
      state.withLock { $0.inFlight -= 1 }
      gate?.markExited()
      return result
    }
  }

  private struct UnavailablePostPublisher: PostCreating {
    var capabilities: PostCreationCapabilities { [] }
    func create(
      _ request: PostCreation, owner: AccountRef,
      beforeSend: @escaping @Sendable () async throws -> Void,
      onDispatched: @escaping @Sendable () -> Void
    ) async throws -> PostIdentity {
      throw PublishingError.unavailable
    }
  }

  private struct UnavailableThreadVerifier: ThreadPostVerifying {
    func detail(_ post: PostIdentity, owner: AccountRef) async throws -> ThreadPostDetail {
      throw PublishingError.unavailable
    }
  }

  private struct Fixture {
    let owner: AccountRef
    let drafts: DraftStore
    let threads: ThreadDraftStore
    let attachments: AttachmentStore
    let coordinator: ThreadPublishCoordinator
    let root: URL
  }

  private func setup() async throws -> Fixture {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = AccountRef(id: AccountID(userID: "thread-length-offmain"), sessionGeneration: 1)
    let context = UUID()
    try await database.beginLogin(account: owner.id, contextID: context)
    try await database.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: owner.id, loginContextID: context),
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await database.commitLogin(contextID: context)
    try await database.finishLoginCleanup(contextID: context)
    let drafts = DraftStore(persistence: database)
    let threads = ThreadDraftStore(persistence: database)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let attachments = AttachmentStore(root: root)
    let publisher = PublishCoordinator(
      drafts: drafts, attachments: attachments,
      uploader: MediaUploader(
        commands: UnavailableUploadCommands(), policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("segments")),
      publisher: UnavailablePostPublisher(),
      category: { _, _ in "tweet_image" }, threadDrafts: threads)
    let coordinator = ThreadPublishCoordinator(
      threads: threads, drafts: drafts, publishing: publisher,
      verifier: UnavailableThreadVerifier())
    return Fixture(
      owner: owner, drafts: drafts, threads: threads, attachments: attachments,
      coordinator: coordinator, root: root)
  }

  private func makeLongValidText(seed: Int) -> String {
    let text = String(repeating: "👨🏻‍👩🏽‍👧🏽‍👦🏻", count: 110) + " https://example.com/\(seed)"
    #expect(text.utf8.count > ThreadComposerModel.asyncLengthUTF8Threshold)
    #expect(PostLength.remaining(text) >= 0)
    return text
  }

  private func makeLongOverLimit(seed: Int) -> String {
    let text = "Part\(seed)-" + String(repeating: "中", count: 1400)
    #expect(text.utf8.count > ThreadComposerModel.asyncLengthUTF8Threshold)
    #expect(PostLength.remaining(text) < 0)
    return text
  }

  private func track(_ read: () -> Void) -> (
    stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation
  ) {
    let stream = AsyncStream<Void>.makeStream()
    withObservationTracking(read) { stream.continuation.yield(()) }
    return stream
  }

  private func count(
    _ tracked: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)
  ) async -> Int {
    tracked.continuation.finish()
    var total = 0
    for await _ in tracked.stream { total += 1 }
    return total
  }

  @Test func shortStaysSyncLongRunsOffMainWithoutStaleDisplayPublishOrSiblingInvalidation()
    async throws
  {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let probe = LengthProbe()
    let items = (0..<ThreadDraft.maximumItems).map { index in
      Draft(owner: f.owner.id, target: .newPost, text: "Part \(index)")
    }
    let model = ThreadComposerModel(
      owner: f.owner, group: ThreadDraft(owner: f.owner.id, items: items),
      threads: f.threads, drafts: f.drafts, attachments: f.attachments,
      coordinator: f.coordinator, publishingAvailable: true,
      measureRemaining: nil, measureLongRemaining: { await probe.measure($0) })
    await model.reload()
    let firstID = model.group.items[0].id
    let siblingID = model.group.items[1].id

    // At or below 4096 UTF-8 stays on the synchronous fast path.
    let boundary = String(repeating: "x", count: ThreadComposerModel.asyncLengthUTF8Threshold)
    model.setText(boundary, for: firstID)
    #expect(probe.calls.isEmpty)
    #expect(model.displayRemaining(for: firstID) == PostLength.remaining(boundary))
    #expect(!model.canPublish)

    model.setText("Ready part 0", for: firstID)
    #expect(probe.calls.isEmpty)
    #expect(model.displayRemaining(for: firstID) == PostLength.remaining("Ready part 0"))
    #expect(model.canPublish)

    let siblingReads = track {
      _ = model.text(for: siblingID)
      _ = model.displayRemaining(for: siblingID)
    }

    // Above 4096 UTF-8 clears display count and blocks publish until off-main finishes.
    let longValid = makeLongValidText(seed: 1)
    let validGate = MeasurementGate()
    probe.armGate(validGate)
    model.setText(longValid, for: firstID)
    await validGate.waitUntilEntered()

    #expect(model.displayRemaining(for: firstID) == nil)
    #expect(!model.canPublish)
    #expect(model.remaining(for: firstID) == PostLength.remaining(longValid))
    #expect(model.displayRemaining(for: firstID) == nil)
    #expect(probe.calls.count == 1)
    #expect(probe.calls[0].ranOnMainThread == false)

    validGate.release()
    try await waitForObservation { model.displayRemaining(for: firstID) != nil }
    #expect(model.displayRemaining(for: firstID) == PostLength.remaining(longValid))
    #expect(model.canPublish)
    #expect(await count(siblingReads) == 0)

    // Subsequent over-limit edit clears stale count and blocks publish immediately.
    let longOver = makeLongOverLimit(seed: 2)
    let overGate = MeasurementGate()
    probe.armGate(overGate)
    model.setText(longOver, for: firstID)
    await overGate.waitUntilEntered()
    #expect(model.displayRemaining(for: firstID) == nil)
    #expect(!model.canPublish)

    overGate.release()
    try await waitForObservation { model.displayRemaining(for: firstID) != nil }
    #expect(model.displayRemaining(for: firstID) == PostLength.remaining(longOver))
    #expect(!model.canPublish)
  }

  @Test func twentyFiveLongPartsDrainSeriallyAndCoalesceRapidEdits() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let probe = LengthProbe()
    let firstGate = MeasurementGate()
    probe.armGate(firstGate)

    let items = (0..<ThreadDraft.maximumItems).map { index in
      Draft(owner: f.owner.id, target: .newPost, text: makeLongOverLimit(seed: index))
    }
    let model = ThreadComposerModel(
      owner: f.owner, group: ThreadDraft(owner: f.owner.id, items: items),
      threads: f.threads, drafts: f.drafts, attachments: f.attachments,
      coordinator: f.coordinator, publishingAvailable: true,
      measureRemaining: nil, measureLongRemaining: { await probe.measure($0) })
    await model.reload()
    await firstGate.waitUntilEntered()

    #expect(probe.inFlight == 1)
    #expect(probe.maxConcurrent == 1)

    let firstID = model.group.items[0].id
    let skippedA = makeLongOverLimit(seed: 101)
    let skippedB = makeLongOverLimit(seed: 102)
    let finalText = makeLongValidText(seed: 103)
    model.setText(skippedA, for: firstID)
    model.setText(skippedB, for: firstID)
    model.setText(finalText, for: firstID)
    #expect(model.displayRemaining(for: firstID) == nil)
    #expect(probe.maxConcurrent == 1)

    firstGate.release()
    try await waitForObservation {
      model.group.items.allSatisfy { model.displayRemaining(for: $0.id) != nil }
    }

    #expect(probe.maxConcurrent == 1)
    #expect(probe.calls.allSatisfy { !$0.ranOnMainThread })
    let measuredTexts = Set(probe.calls.map(\.text))
    #expect(!measuredTexts.contains(skippedA))
    #expect(!measuredTexts.contains(skippedB))
    #expect(measuredTexts.contains(finalText))
    #expect(model.displayRemaining(for: firstID) == PostLength.remaining(finalText))
    for item in model.group.items.dropFirst() {
      #expect(model.displayRemaining(for: item.id) == PostLength.remaining(item.text))
    }
  }

  @Test func discardReorderRemoveAndInvalidateNeverPolluteState() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let probe = LengthProbe()
    let model = ThreadComposerModel(
      owner: f.owner,
      group: ThreadDraft(
        owner: f.owner.id,
        items: [
          Draft(owner: f.owner.id, target: .newPost, text: "Saved first"),
          Draft(owner: f.owner.id, target: .newPost, text: "Saved second"),
        ]),
      threads: f.threads, drafts: f.drafts, attachments: f.attachments,
      coordinator: f.coordinator, publishingAvailable: true,
      measureRemaining: nil, measureLongRemaining: { await probe.measure($0) })
    await model.reload()
    let firstID = model.group.items[0].id
    let secondID = model.group.items[1].id

    // Discard reverts to saved short text immediately; late background result is ignored.
    let discardGate = MeasurementGate()
    probe.armGate(discardGate)
    model.setText(makeLongOverLimit(seed: 10), for: firstID)
    await discardGate.waitUntilEntered()
    #expect(model.displayRemaining(for: firstID) == nil && !model.canPublish)
    model.discardTextChanges()
    #expect(model.displayRemaining(for: firstID) == PostLength.remaining("Saved first"))
    #expect(model.canPublish)
    discardGate.release()
    await discardGate.waitUntilExited()
    await Task.yield()
    #expect(model.displayRemaining(for: firstID) == PostLength.remaining("Saved first"))
    #expect(model.canPublish)

    // Reordering while measuring lands the completed count on the stable item UUID.
    let longValid = makeLongValidText(seed: 20)
    let moveGate = MeasurementGate()
    probe.armGate(moveGate)
    model.setText(longValid, for: secondID)
    await moveGate.waitUntilEntered()
    await model.move(IndexSet(integer: 1), to: 0)
    #expect(model.group.items[0].id == secondID)
    #expect(model.displayRemaining(for: secondID) == nil && !model.canPublish)
    moveGate.release()
    try await waitForObservation { model.displayRemaining(for: secondID) != nil }
    #expect(model.displayRemaining(for: secondID) == PostLength.remaining(longValid))
    #expect(model.canPublish)

    // Removing a part while measuring discards its late result cleanly.
    await model.add()
    let thirdID = model.group.items[2].id
    let removeGate = MeasurementGate()
    probe.armGate(removeGate)
    model.setText(makeLongOverLimit(seed: 30), for: thirdID)
    await removeGate.waitUntilEntered()
    await model.remove(IndexSet(integer: 2))
    removeGate.release()
    await removeGate.waitUntilExited()
    await Task.yield()
    #expect(model.group.items.count == 2)
    #expect(model.displayRemaining(for: secondID) == PostLength.remaining(longValid))
    #expect(model.canPublish)

    // Invalidating cancels in-flight work and prevents late completion or respawn.
    let invalidGate = MeasurementGate()
    probe.armGate(invalidGate)
    model.setText(makeLongOverLimit(seed: 40), for: firstID)
    await invalidGate.waitUntilEntered()
    model.invalidate()
    let callsAtInvalidate = probe.calls.count
    invalidGate.release()
    await invalidGate.waitUntilExited()
    await Task.yield()
    #expect(model.displayRemaining(for: firstID) == nil)
    #expect(!model.canPublish)
    #expect(probe.calls.count == callsAtInvalidate)
  }

  @Test func recoveryVerificationVideoSourceAndSyncInjectedClosureStayIntact() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }

    // Recovery and verification stay enabled even while a later long part is still measuring.
    let recoveryProbe = LengthProbe()
    let recoveryGate = MeasurementGate()
    let saved = try await f.threads.save(
      ThreadDraft(
        owner: f.owner.id,
        items: [
          Draft(owner: f.owner.id, target: .newPost, text: "First"),
          Draft(owner: f.owner.id, target: .newPost, text: makeLongOverLimit(seed: 50)),
        ]), owner: f.owner)
    let grant = try await f.threads.begin(saved, owner: f.owner)
    let receipt = try await f.threads.beginPublication(
      saved.items[0], grant: grant, owner: f.owner)
    await f.threads.end(grant)

    recoveryProbe.armGate(recoveryGate)
    let recoveryModel = ThreadComposerModel(
      owner: f.owner, group: saved, threads: f.threads, drafts: f.drafts,
      attachments: f.attachments, coordinator: f.coordinator, publishingAvailable: true,
      measureRemaining: nil, measureLongRemaining: { await recoveryProbe.measure($0) })
    await recoveryGate.waitUntilEntered()
    await recoveryModel.reload()
    #expect(recoveryModel.publication?.phase == .uncertain(receipt.attempt))
    #expect(!recoveryModel.canEdit && !recoveryModel.canPublish)
    #expect(recoveryModel.displayRemaining(for: saved.items[1].id) == nil)

    try await f.drafts.confirmPublication(
      receipt, post: PostIdentity(postID: "ack-50"), owner: f.owner)
    await recoveryModel.reload()
    #expect(recoveryModel.publication?.phase == .needsVerification(PostIdentity(postID: "ack-50")))
    #expect(!recoveryModel.canEdit && recoveryModel.canPublish)
    #expect(recoveryModel.displayRemaining(for: saved.items[1].id) == nil)
    recoveryGate.release()
    try await waitForObservation { recoveryModel.displayRemaining(for: saved.items[1].id) != nil }
    #expect(recoveryModel.canPublish)

    // videoSource composed text crossing 4096 UTF-8 measures both raw and submitted text off-main.
    let videoSource = try #require(
      DraftVideoSource(
        post: PostIdentity(postID: "42"), author: UserIdentity(userID: "7"), username: "roost"))
    let nearThreshold = String(repeating: "a", count: 4080)
    #expect(nearThreshold.utf8.count <= ThreadComposerModel.asyncLengthUTF8Threshold)
    #expect(
      videoSource.compose(nearThreshold).utf8.count > ThreadComposerModel.asyncLengthUTF8Threshold)
    let videoProbe = LengthProbe()
    let videoModel = ThreadComposerModel(
      owner: f.owner,
      group: ThreadDraft(
        owner: f.owner.id,
        items: [
          Draft(
            owner: f.owner.id, target: .newPost, text: nearThreshold, videoSource: videoSource),
          Draft(owner: f.owner.id, target: .newPost, text: "Second"),
        ]),
      threads: f.threads, drafts: f.drafts, attachments: f.attachments,
      coordinator: f.coordinator, publishingAvailable: true,
      measureRemaining: nil, measureLongRemaining: { await videoProbe.measure($0) })
    await videoModel.reload()
    let videoPartID = videoModel.group.items[0].id
    try await waitForObservation { videoModel.displayRemaining(for: videoPartID) != nil }
    #expect(videoModel.displayRemaining(for: videoPartID) == PostLength.remaining(nearThreshold))
    #expect(!videoModel.canPublish)
    #expect(videoProbe.calls.map(\.text) == [nearThreshold, videoSource.compose(nearThreshold)])
    #expect(videoProbe.calls.allSatisfy { !$0.ranOnMainThread })

    // Injected non-Sendable measureRemaining preserves synchronous semantics above 4096 UTF-8.
    var syncCalls = 0
    let syncModel = ThreadComposerModel(
      owner: f.owner, threads: f.threads, drafts: f.drafts,
      attachments: f.attachments, coordinator: f.coordinator, publishingAvailable: true,
      measureRemaining: { text in
        syncCalls += 1
        return PostLength.remaining(text)
      })
    await syncModel.reload()
    let syncPartID = syncModel.group.items[0].id
    let longSync = makeLongOverLimit(seed: 60)
    let before = syncCalls
    syncModel.setText(longSync, for: syncPartID)
    #expect(syncCalls == before + 1)
    #expect(syncModel.displayRemaining(for: syncPartID) == PostLength.remaining(longSync))
    #expect(syncModel.remaining(for: syncPartID) == PostLength.remaining(longSync))
  }

  @Test func subThresholdNonASCIIAndVideoSourceRunOffMainWithPlaceholderAndShrinkBackToSync()
    async throws
  {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let probe = LengthProbe()
    let model = ThreadComposerModel(
      owner: f.owner,
      group: ThreadDraft(
        owner: f.owner.id,
        items: [
          Draft(owner: f.owner.id, target: .newPost, text: "First"),
          Draft(owner: f.owner.id, target: .newPost, text: "Second"),
        ]),
      threads: f.threads, drafts: f.drafts, attachments: f.attachments,
      coordinator: f.coordinator, publishingAvailable: true,
      measureRemaining: nil, measureLongRemaining: { await probe.measure($0) })
    await model.reload()
    let firstID = model.group.items[0].id

    // Valid 140 common Han (420 UTF-8 bytes) stays on the synchronous fast path.
    let han140 = String(repeating: "中", count: 140)
    #expect(han140.utf8.count == 420)
    model.setText(han140, for: firstID)
    #expect(probe.calls.isEmpty)
    #expect(model.displayRemaining(for: firstID) == 0)
    #expect(model.canPublish)

    // Sub-4096 CJK + punctuation + URL clears display placeholder and runs off-main.
    let cjkWithLink = String(repeating: "中", count: 475) + "。 https://example.com/cjk"
    #expect(cjkWithLink.utf8.count <= ThreadComposerModel.asyncLengthUTF8Threshold)
    let firstGate = MeasurementGate()
    probe.armGate(firstGate)
    model.setText(cjkWithLink, for: firstID)
    await firstGate.waitUntilEntered()
    #expect(model.displayRemaining(for: firstID) == nil)
    #expect(!model.canPublish)
    #expect(model.remaining(for: firstID) == PostLength.remaining(cjkWithLink))
    #expect(model.displayRemaining(for: firstID) == nil)
    #expect(probe.calls.count == 1)
    #expect(probe.calls[0].ranOnMainThread == false)

    firstGate.release()
    try await waitForObservation { model.displayRemaining(for: firstID) != nil }
    #expect(model.displayRemaining(for: firstID) == PostLength.remaining(cjkWithLink))
    #expect(!model.canPublish)

    // Re-editing to 1000 Kana restores the nil placeholder; shrinking to 140 Han finishes
    // synchronously immediately and ignores the stale off-main Kana measurement.
    let kana = String(repeating: "あ", count: 1000)
    #expect(kana.utf8.count <= ThreadComposerModel.asyncLengthUTF8Threshold)
    let shrinkGate = MeasurementGate()
    probe.armGate(shrinkGate)
    model.setText(kana, for: firstID)
    await shrinkGate.waitUntilEntered()
    #expect(model.displayRemaining(for: firstID) == nil)
    #expect(!model.canPublish)

    model.setText(han140, for: firstID)
    #expect(model.displayRemaining(for: firstID) == 0)
    #expect(model.canPublish)

    shrinkGate.release()
    await shrinkGate.waitUntilExited()
    await Task.yield()
    #expect(model.displayRemaining(for: firstID) == 0)
    #expect(model.canPublish)

    // videoSource composed text crossing the non-ASCII threshold measures raw and submitted
    // off-main while keeping displayRemaining nil until completion.
    let videoSource = try #require(
      DraftVideoSource(
        post: PostIdentity(postID: "42"), author: UserIdentity(userID: "7"), username: "roost"))
    let nearNonASCII = String(repeating: "中", count: 165)
    #expect(nearNonASCII.utf8.count <= ComposerTextCounting.nonASCIISynchronousByteLimit)
    #expect(
      videoSource.compose(nearNonASCII).utf8.count
        > ComposerTextCounting.nonASCIISynchronousByteLimit)
    #expect(
      videoSource.compose(nearNonASCII).utf8.count <= ThreadComposerModel.asyncLengthUTF8Threshold)
    let videoProbe = LengthProbe()
    let videoGate = MeasurementGate()
    videoProbe.armGate(videoGate)
    let videoModel = ThreadComposerModel(
      owner: f.owner,
      group: ThreadDraft(
        owner: f.owner.id,
        items: [
          Draft(
            owner: f.owner.id, target: .newPost, text: nearNonASCII, videoSource: videoSource),
          Draft(owner: f.owner.id, target: .newPost, text: "Second"),
        ]),
      threads: f.threads, drafts: f.drafts, attachments: f.attachments,
      coordinator: f.coordinator, publishingAvailable: true,
      measureRemaining: nil, measureLongRemaining: { await videoProbe.measure($0) })
    await videoGate.waitUntilEntered()
    await videoModel.reload()
    let videoPartID = videoModel.group.items[0].id
    #expect(videoModel.displayRemaining(for: videoPartID) == nil)
    #expect(!videoModel.canPublish)

    videoGate.release()
    try await waitForObservation { videoModel.displayRemaining(for: videoPartID) != nil }
    #expect(videoModel.displayRemaining(for: videoPartID) == PostLength.remaining(nearNonASCII))
    #expect(!videoModel.canPublish)
    #expect(videoProbe.calls.map(\.text) == [nearNonASCII, videoSource.compose(nearNonASCII)])
    #expect(videoProbe.calls.allSatisfy { !$0.ranOnMainThread })
  }
}
