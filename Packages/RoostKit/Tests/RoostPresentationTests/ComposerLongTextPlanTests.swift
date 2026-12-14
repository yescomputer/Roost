import Foundation
import Observation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostTestSupport
import RoostText
import Synchronization
import Testing

@testable import RoostUI

@Suite(.timeLimit(.minutes(1))) @MainActor struct ComposerLongTextPlanTests {
  @Test func longTextEvaluatesOffMainThreadAndMatchesSynchronousEligibility() async throws {
    let fixture = try await makeFixture()
    defer { fixture.cleanup() }
    let model = fixture.model()
    let opened = Date(timeIntervalSince1970: 1_800_000_000)

    let started = TestEvents<Bool>()
    let gate = TestSuspension()
    let evaluations = Mutex(0)
    model.publicationPlanEvaluator = { inputs in
      evaluations.withLock { $0 += 1 }
      started.send(currentThreadIsMain())
      try await gate.wait()
      return inputs.evaluate()
    }

    let validLongText = longValidPost()
    #expect(validLongText.utf8.count > PublicationPlanInputs.asynchronousUTF8Threshold)
    model.text = validLongText

    let taskID = try #require(model.asynchronousPublicationPlanTaskID)
    #expect(model.displayRemaining == nil)
    #expect(!model.displayCanPost)
    model.setScheduling(true, now: opened)
    #expect(!model.displayCanSchedule(now: opened))
    model.setScheduling(false)

    let work = Task { await model.preparePublicationPlan(for: taskID.inputs) }
    let ranOnMain = try await started.next()
    #expect(!ranOnMain)
    #expect(model.displayRemaining == nil)
    #expect(!model.displayCanPost)

    gate.release()
    try await waitForObservation { model.displayRemaining != nil }
    await work.value

    #expect(model.displayRemaining == model.remaining)
    #expect(model.remaining == 20)
    #expect(model.displayCanPost == model.canPost)
    #expect(model.displayCanPost)
    #expect(evaluations.withLock { $0 } == 1)

    // Toggling scheduling reuses the prepared cache without re-running background evaluation.
    model.setScheduling(true, now: opened)
    #expect(model.displayCanSchedule(now: opened) == model.canSchedule(now: opened))
    #expect(model.displayCanSchedule(now: opened))
    #expect(!model.displayCanPost)
    #expect(evaluations.withLock { $0 } == 1)

    // Over-limit long text stays disabled until ready, then reports exact negative remaining.
    let overLimitGate = TestSuspension()
    model.publicationPlanEvaluator = { inputs in
      evaluations.withLock { $0 += 1 }
      started.send(currentThreadIsMain())
      try await overLimitGate.wait()
      return inputs.evaluate()
    }
    model.text = longOverLimitPost()
    let overID = try #require(model.asynchronousPublicationPlanTaskID)
    #expect(model.displayRemaining == nil)
    #expect(!model.displayCanSchedule(now: opened))
    model.setScheduling(false)
    #expect(!model.displayCanPost)

    let overWork = Task { await model.preparePublicationPlan(for: overID.inputs) }
    #expect(!(try await started.next()))
    overLimitGate.release()
    try await waitForObservation { model.displayRemaining != nil }
    await overWork.value

    #expect(model.displayRemaining == model.remaining)
    #expect(model.remaining < 0)
    #expect(model.displayCanPost == model.canPost)
    #expect(!model.displayCanPost)
    model.setScheduling(true, now: opened)
    #expect(model.displayCanSchedule(now: opened) == model.canSchedule(now: opened))
    #expect(!model.displayCanSchedule(now: opened))
  }

  @Test func rapidEditCancellationAndDraftSwitchDiscardStaleResults() async throws {
    let fixture = try await makeFixture()
    defer { fixture.cleanup() }
    let model = fixture.model()

    let startedA = TestEvents<Void>()
    let gateA = TestSuspension()
    let gateB = TestSuspension()
    let textA = longValidPost()
    let textB = longOverLimitPost()

    model.publicationPlanEvaluator = { inputs in
      if inputs.text == textA {
        startedA.send(())
        try await gateA.wait()
      } else {
        try await gateB.wait()
      }
      return inputs.evaluate()
    }

    model.text = textA
    let idA = try #require(model.asynchronousPublicationPlanTaskID)
    let taskA = Task { await model.preparePublicationPlan(for: idA.inputs) }
    try await startedA.next()

    // Editing before taskA completes discards taskA's result even if taskA finishes uncancelled.
    model.text = textB
    let idB = try #require(model.asynchronousPublicationPlanTaskID)
    #expect(idA != idB)
    #expect(model.displayRemaining == nil)
    #expect(!model.displayCanPost)

    gateA.release()
    await taskA.value
    #expect(model.displayRemaining == nil)
    #expect(!model.displayCanPost)

    // Cancelling an in-flight task (as on view disappear) leaves nothing applied until re-run.
    let startedB = TestEvents<Void>()
    model.publicationPlanEvaluator = { inputs in
      startedB.send(())
      try await gateB.wait()
      return inputs.evaluate()
    }
    let cancelledB = Task { await model.preparePublicationPlan(for: idB.inputs) }
    try await startedB.next()
    cancelledB.cancel()
    await cancelledB.value
    #expect(model.displayRemaining == nil)

    // Returning to the editor re-runs preparation and publishes the current plan.
    model.publicationPlanEvaluator = { $0.evaluate() }
    await model.preparePublicationPlan(for: idB.inputs)
    #expect(model.displayRemaining == model.remaining)
    #expect(!model.displayCanPost)

    // Switching drafts with identical long text still changes task identity so the new model runs.
    let otherDraftModel = fixture.model()
    otherDraftModel.text = textB
    let otherID = try #require(otherDraftModel.asynchronousPublicationPlanTaskID)
    #expect(otherID != idB)
    #expect(otherDraftModel.displayRemaining == nil)
  }

  @Test func attachmentAndVideoSourceChangesInvalidateAndReevaluateLongText() async throws {
    let fixture = try await makeFixture()
    defer { fixture.cleanup() }
    let photo = DraftAttachment(
      id: UUID(), relativePath: "photo.png", contentType: "image/png", byteCount: 1024)
    let validLong = longValidPost()
    let draft = Draft(
      id: UUID(), owner: fixture.owner.id, target: .newPost, text: validLong, attachments: [photo])
    let model = fixture.model(draft: draft)

    // Non-failed attachments do not observe text edits or trigger synchronous PostLength.
    let observed = Mutex(false)
    withObservationTracking {
      #expect(model.displayAttachmentUploadState(for: photo) == .idle)
    } onChange: {
      observed.withLock { $0 = true }
    }
    model.text = validLong + " "
    #expect(!observed.withLock { $0 })
    model.text = validLong

    // A failed attachment keeps retry disabled until long-text evaluation finishes.
    model.publication = PublishTaskSnapshot(
      attempt: UUID(), publicationAttempt: nil, owner: fixture.owner, draft: model.unsentCandidate,
      phase: .failed(.uploading), completedAttachments: 0, totalAttachments: 1,
      upload: nil, stopping: false, failedAttachmentID: photo.id)
    #expect(model.displayAttachmentUploadState(for: photo) == .failed(canRetry: false))

    let initialID = try #require(model.asynchronousPublicationPlanTaskID)
    await model.preparePublicationPlan(for: initialID.inputs)
    #expect(model.displayCanPost)
    #expect(model.displayAttachmentUploadState(for: photo) == .failed(canRetry: true))

    // Editing text immediately disables stale retry without synchronous fallback.
    model.text = validLong + " !"
    #expect(model.displayRemaining == nil)
    #expect(model.displayAttachmentUploadState(for: photo) == .failed(canRetry: false))
    model.text = validLong
    let restoredID = try #require(model.asynchronousPublicationPlanTaskID)
    await model.preparePublicationPlan(for: restoredID.inputs)
    #expect(model.displayAttachmentUploadState(for: photo) == .failed(canRetry: true))

    // Excess ALT text invalidates the plan and updates eligibility after background evaluation.
    model.setAltText(String(repeating: "a", count: 1001), for: photo.id)
    let altID = try #require(model.asynchronousPublicationPlanTaskID)
    #expect(altID != restoredID)
    #expect(model.displayRemaining == nil)
    #expect(!model.displayCanPost)
    await model.preparePublicationPlan(for: altID.inputs)
    #expect(!model.displayCanPost)
    #expect(!model.canPost)

    // Attaching and removing a Post Video source changes both remaining count and postability.
    model.publication = nil
    model.removeAttachment(photo.id)
    let plainID = try #require(model.asynchronousPublicationPlanTaskID)
    await model.preparePublicationPlan(for: plainID.inputs)
    let remainingWithoutVideo = try #require(model.displayRemaining)
    #expect(remainingWithoutVideo > 0)
    #expect(model.displayCanPost)

    let videoSource = try #require(
      DraftVideoSource(
        post: PostIdentity(postID: "1234567890"), author: UserIdentity(userID: "42"),
        username: "alice"))
    #expect(model.attachVideoSource(videoSource))
    let videoID = try #require(model.asynchronousPublicationPlanTaskID)
    #expect(videoID != plainID)
    #expect(model.displayRemaining == nil)
    #expect(!model.displayCanPost)

    await model.preparePublicationPlan(for: videoID.inputs)
    let remainingWithVideo = try #require(model.displayRemaining)
    #expect(remainingWithVideo == model.remaining)
    #expect(remainingWithVideo < remainingWithoutVideo)
    #expect(remainingWithVideo < 0)
    #expect(!model.displayCanPost)
    #expect(!model.canPost)

    model.removeVideoSource()
    let removedVideoID = try #require(model.asynchronousPublicationPlanTaskID)
    #expect(model.displayRemaining == nil)
    await model.preparePublicationPlan(for: removedVideoID.inputs)
    #expect(model.displayRemaining == remainingWithoutVideo)
    #expect(model.displayCanPost)
  }

  @Test func shortTextUsesSynchronousFastPathWithZeroBackgroundWork() async throws {
    let fixture = try await makeFixture()
    defer { fixture.cleanup() }
    let model = fixture.model()
    let opened = Date(timeIntervalSince1970: 1_800_000_000)
    let backgroundCalls = Mutex(0)
    model.publicationPlanEvaluator = { inputs in
      backgroundCalls.withLock { $0 += 1 }
      return inputs.evaluate()
    }

    model.text = "Hello https://example.com"
    #expect(model.asynchronousPublicationPlanTaskID == nil)
    #expect(model.displayRemaining == model.remaining)
    #expect(model.displayCanPost == model.canPost)
    #expect(model.displayCanPost)
    model.setScheduling(true, now: opened)
    #expect(model.displayCanSchedule(now: opened) == model.canSchedule(now: opened))
    #expect(model.displayCanSchedule(now: opened))
    model.setScheduling(false)
    #expect(backgroundCalls.withLock { $0 } == 0)
  }

  @Test
  func subThresholdNonASCIIEvaluatesOffMainClearsPlaceholderOnReeditAndReturnsToSyncOnShrink()
    async throws
  {
    let fixture = try await makeFixture()
    defer { fixture.cleanup() }
    let model = fixture.model()
    let opened = Date(timeIntervalSince1970: 1_800_000_000)

    let backgroundCalls = Mutex(0)
    model.publicationPlanEvaluator = { inputs in
      backgroundCalls.withLock { $0 += 1 }
      return inputs.evaluate()
    }

    // Valid 140 common Han stays sync; the thresholds are in ComposerTextCountingTests.
    let han140 = String(repeating: "中", count: 140)
    model.text = han140
    #expect(model.asynchronousPublicationPlanTaskID == nil)
    #expect(model.displayRemaining == model.remaining)
    #expect(model.displayCanPost == model.canPost)
    #expect(model.displayCanPost)
    #expect(backgroundCalls.withLock { $0 } == 0)

    // Sub-4096 non-ASCII text with punctuation and a URL routes off the main thread.
    let cjkWithLink = String(repeating: "中", count: 475) + "。 https://example.com/cjk"
    let kana = String(repeating: "あ", count: 1000)

    let started = TestEvents<Bool>()
    let firstGate = TestSuspension()
    model.publicationPlanEvaluator = { inputs in
      started.send(currentThreadIsMain())
      try await firstGate.wait()
      return inputs.evaluate()
    }

    model.text = cjkWithLink
    let firstID = try #require(model.asynchronousPublicationPlanTaskID)
    #expect(model.displayRemaining == nil)
    #expect(!model.displayCanPost)
    model.setScheduling(true, now: opened)
    #expect(!model.displayCanSchedule(now: opened))
    model.setScheduling(false)

    let firstWork = Task { await model.preparePublicationPlan(for: firstID.inputs) }
    #expect(!(try await started.next()))
    #expect(model.displayRemaining == nil)
    firstGate.release()
    try await waitForObservation { model.displayRemaining != nil }
    await firstWork.value
    #expect(model.displayRemaining == model.remaining)
    #expect(model.remaining < 0)
    #expect(!model.displayCanPost)

    // Re-editing clears the count back to the placeholder; shrinking back to 140 Han is sync
    // immediately and drops any stale in-flight non-ASCII evaluation.
    let shrinkGate = TestSuspension()
    model.publicationPlanEvaluator = { inputs in
      started.send(currentThreadIsMain())
      try await shrinkGate.wait()
      return inputs.evaluate()
    }
    model.text = kana
    let kanaID = try #require(model.asynchronousPublicationPlanTaskID)
    #expect(model.displayRemaining == nil)
    #expect(!model.displayCanPost)
    let kanaWork = Task { await model.preparePublicationPlan(for: kanaID.inputs) }
    #expect(!(try await started.next()))

    model.text = han140
    #expect(model.asynchronousPublicationPlanTaskID == nil)
    #expect(model.displayRemaining == 0)
    #expect(model.displayRemaining == model.remaining)
    #expect(model.displayCanPost)

    shrinkGate.release()
    await kanaWork.value
    #expect(model.displayRemaining == 0)
    #expect(model.displayCanPost)
  }

  @Test func videoSourceCrossingTheNonASCIIThresholdMatchesComposedDispatch() async throws {
    let fixture = try await makeFixture()
    defer { fixture.cleanup() }
    let model = fixture.model()
    let videoSource = try #require(
      DraftVideoSource(
        post: PostIdentity(postID: "42"), author: UserIdentity(userID: "7"), username: "roost"))

    let started = TestEvents<Bool>()
    let backgroundCalls = Mutex(0)
    model.publicationPlanEvaluator = { inputs in
      backgroundCalls.withLock { $0 += 1 }
      started.send(currentThreadIsMain())
      return inputs.evaluate()
    }

    // 140 Han with a video source stays synchronous.
    model.text = String(repeating: "中", count: 140)
    #expect(model.attachVideoSource(videoSource))
    #expect(model.asynchronousPublicationPlanTaskID == nil)
    #expect(model.displayRemaining == model.remaining)
    #expect(backgroundCalls.withLock { $0 } == 0)
    model.removeVideoSource()

    // Non-ASCII text that is sync alone dispatches async once attaching the video source makes
    // the submitted text cross the non-ASCII threshold.
    let nearNonASCII = String(repeating: "中", count: 165)
    model.text = nearNonASCII
    #expect(model.asynchronousPublicationPlanTaskID == nil)
    #expect(model.displayRemaining == model.remaining)
    #expect(backgroundCalls.withLock { $0 } == 0)

    #expect(model.attachVideoSource(videoSource))
    let nonASCIIVideoID = try #require(model.asynchronousPublicationPlanTaskID)
    #expect(model.displayRemaining == nil)
    #expect(!model.displayCanPost)
    await model.preparePublicationPlan(for: nonASCIIVideoID.inputs)
    #expect(!(try await started.next()))
    #expect(model.displayRemaining == model.remaining)
    #expect(!model.displayCanPost)

    model.removeVideoSource()
    #expect(model.asynchronousPublicationPlanTaskID == nil)
    #expect(model.displayRemaining == model.remaining)
  }

  private struct Fixture {
    let owner: AccountRef
    let drafts: DraftStore
    let attachments: AttachmentStore
    let coordinator: PublishCoordinator
    let root: URL

    @MainActor func model(draft: Draft? = nil) -> ComposerModel {
      ComposerModel(
        owner: owner, draft: draft, drafts: drafts, attachments: attachments,
        publishing: coordinator)
    }

    func cleanup() {
      try? FileManager.default.removeItem(at: root)
    }
  }

  private func makeFixture() async throws -> Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)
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
    let attachments = AttachmentStore(root: root)
    let uploader = MediaUploader(
      commands: UnavailableUploadCommands(), policy: try ProcessingWaitPolicy(), scratch: root)
    let coordinator = PublishCoordinator(
      drafts: drafts, attachments: attachments, uploader: uploader, publisher: StubPostCreator(),
      category: { _, _ in "tweet_image" })
    return Fixture(
      owner: owner, drafts: drafts, attachments: attachments, coordinator: coordinator, root: root)
  }

  private func longValidPost() -> String {
    // 118 family emoji and a link weigh 260, but occupy more than 4 KiB.
    // Appending a Post Video link must push the same text over 280.
    String(repeating: "👨🏻‍👩🏽‍👧🏽‍👦🏻", count: 118) + " https://example.com/video"
  }

  private func longOverLimitPost() -> String {
    String(repeating: "长文测试😀 https://example.com/a ", count: 200)
  }
}

private func currentThreadIsMain() -> Bool {
  Thread.isMainThread
}

private struct StubPostCreator: PostCreating {
  var capabilities: PostCreationCapabilities { [.standard] }
  func create(
    _ request: PostCreation,
    owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    throw PublishingError.unavailable
  }
}

/// Every editor decides between synchronous and off-main length measurement with this one rule:
/// more than 4096 UTF-8 bytes, or more than 512 bytes of which over 320 are non-ASCII excess,
/// either in the edited text or in the text submitted with its video source.
struct ComposerTextCountingTests {
  struct MeasurementCase: Sendable, CustomTestStringConvertible {
    let label: String
    let text: String
    var withVideoSource = false
    var composedBytes: Int?
    let asynchronous: Bool
    var testDescription: String { label }
  }
  static let measurementCases: [MeasurementCase] = [
    .init(label: "empty", text: "", asynchronous: false),
    .init(label: "4096 ASCII bytes", text: ascii(4_096), asynchronous: false),
    .init(label: "4097 ASCII bytes", text: ascii(4_097), asynchronous: true),
    .init(label: "4096 bytes ending in Han", text: ascii(4_093) + "中", asynchronous: false),
    .init(label: "4099 bytes ending in Han", text: ascii(4_096) + "中", asynchronous: true),
    .init(label: "140 Han, 420 bytes", text: han(140), asynchronous: false),
    .init(label: "170 Han, 510 bytes", text: han(170), asynchronous: false),
    .init(label: "171 Han, 513 bytes with 342 excess", text: han(171), asynchronous: true),
    .init(
      label: "128 Han and a long link, 256 excess",
      text: han(128) + " https://example.com/" + ascii(180), asynchronous: false),
    .init(label: "280 Cyrillic, 280 excess", text: cyrillic(280), asynchronous: false),
    .init(label: "320 Cyrillic, 320 excess", text: cyrillic(320), asynchronous: false),
    .init(label: "321 Cyrillic, 321 excess", text: cyrillic(321), asynchronous: true),
    .init(
      label: "Han, punctuation and a link under 4 KiB",
      text: han(475) + "。 https://example.com/cjk", asynchronous: true),
    .init(label: "1300 Han and punctuation", text: han(1_300) + "。", asynchronous: true),
    .init(label: "1000 Kana", text: String(repeating: "あ", count: 1_000), asynchronous: true),
    .init(label: "1000 Hangul", text: String(repeating: "한", count: 1_000), asynchronous: true),
    .init(
      label: "140 Han with a video source", text: han(140), withVideoSource: true,
      composedBytes: 458, asynchronous: false),
    .init(
      label: "165 Han with a video source crossing the non-ASCII limit", text: han(165),
      withVideoSource: true, composedBytes: 533, asynchronous: true),
    .init(label: "165 Han without a video source", text: han(165), asynchronous: false),
    .init(
      label: "4058 ASCII with a video source, 4096 composed", text: ascii(4_058),
      withVideoSource: true, composedBytes: 4_096, asynchronous: false),
    .init(
      label: "4059 ASCII with a video source, 4097 composed", text: ascii(4_059),
      withVideoSource: true, composedBytes: 4_097, asynchronous: true),
    .init(
      label: "4088 ASCII already containing the source link",
      text: ascii(4_050) + " " + sourceLink, withVideoSource: true, composedBytes: 4_088,
      asynchronous: false),
    .init(
      label: "4097 ASCII with a video source", text: ascii(4_097), withVideoSource: true,
      asynchronous: true),
  ]
  private static let sourceLink = "https://x.com/roost/status/42/video/1"
  private static func ascii(_ count: Int) -> String { String(repeating: "a", count: count) }
  private static func han(_ count: Int) -> String { String(repeating: "中", count: count) }
  private static func cyrillic(_ count: Int) -> String { String(repeating: "Д", count: count) }

  @Test(arguments: measurementCases)
  func measurementLeavesTheMainThreadOnlyPastItsLimits(_ row: MeasurementCase) throws {
    guard row.withVideoSource else {
      #expect(ComposerTextCounting.requiresAsynchronousMeasurement(row.text) == row.asynchronous)
      #expect(
        ComposerTextCounting.requiresAsynchronousMeasurement(row.text, videoSource: nil)
          == row.asynchronous)
      return
    }
    let source = try #require(
      DraftVideoSource(
        post: PostIdentity(postID: "42"), author: UserIdentity(userID: "7"), username: "roost"))
    #expect(source.url.absoluteString == Self.sourceLink)
    let composed = source.compose(row.text)
    if let bytes = row.composedBytes { #expect(composed.utf8.count == bytes) }
    let measured = ComposerTextCounting.requiresAsynchronousMeasurement(
      row.text, videoSource: source)
    #expect(measured == row.asynchronous)
    // The fast path never disagrees with measuring both the edited and the submitted text.
    #expect(
      measured
        == (ComposerTextCounting.requiresAsynchronousMeasurement(row.text)
          || ComposerTextCounting.requiresAsynchronousMeasurement(composed)))
  }
}
