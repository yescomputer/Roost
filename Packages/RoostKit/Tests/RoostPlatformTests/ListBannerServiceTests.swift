import CoreGraphics
import Foundation
import ImageIO
import RoostCredentials
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostPersistence
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import Synchronization
import Testing
import UniformTypeIdentifiers

@MainActor @Suite(.serialized, .timeLimit(.minutes(3))) struct ListBannerServiceTests {
  func image(_ root: URL) throws -> URL {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let ctx = try #require(
      unsafe CGContext(
        data: nil, width: 1200, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    ctx.setFillColor(CGColor(gray: 0.5, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 1200, height: 400))
    let file = root.appendingPathComponent("SYNTHETIC-banner.png")
    let dest = try #require(
      CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(dest, try #require(ctx.makeImage()), nil)
    #expect(CGImageDestinationFinalize(dest))
    try ListBannerPreparation.validate(file)
    return file
  }
  func source(_ s: SearchListMutationSystem, deadline: Duration = .seconds(1)) throws
    -> LiveListBanners
  {
    LiveListBanners(
      context: s.context, journal: s.journal,
      wait: try ProcessingWaitPolicy(
        minimum: .milliseconds(1), maximum: .milliseconds(2), deadline: deadline))
  }
  /// The upload host may set a Cookie on any answer. That rotation belongs to the flow's own
  /// account session, so the banner is still uploaded, applied and confirmed.
  @Test(arguments: ["INIT", "APPEND", "FINALIZE"])
  func ownCookieRotationDuringTheFlowStillSavesTheBanner(_ operation: String) async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    await s.transport.rotateCookies(on: [operation])
    let live = try source(s)
    let result = await live.changeBanner(
      try image(s.base.root), listID: "SYNTHETIC-list", owner: s.base.owner)
    let trace = await s.transport.requests.map {
      URLComponents(url: $0.url!, resolvingAgainstBaseURL: false)?.queryItems?
        .first { $0.name == "command" }?.value ?? $0.url?.lastPathComponent ?? "missing"
    }.joined(separator: ",")
    #expect(result.outcome == .confirmed(.ack), Comment(rawValue: trace))
    #expect(
      try await currentCookies(s.base.accounts, owner: s.base.owner).cookie
        .contains("roost_rotation="),
      Comment(rawValue: trace))
    #expect(await s.transport.writes.filter { $0 == "EditListBanner" }.count == 1)
    #expect(try await live.pending(listID: "SYNTHETIC-list", owner: s.base.owner) == nil)
  }
  @Test(
    arguments: [false, true],
    [
      PostActionFault.none, .materialOffline, .headerOffline, .headerInvalid, .refusal,
      .httpRefusal, .missingACK, .timeout, .connection, .cancelled, .readFailure, .wrongRead,
    ])
  func finalEditAndRemovalTrackOnlyTheirOwnDispatch(_ remove: Bool, _ fault: PostActionFault)
    async throws
  {
    let s = try await SearchListMutationSystem.make(fault)
    defer { s.base.close() }
    if remove { await s.transport.setMedia("SYNTHETIC-original") }
    let live = try source(s)
    let result = await live.changeBanner(
      remove ? nil : (try image(s.base.root)), listID: "SYNTHETIC-list", owner: s.base.owner)
    let writes = await s.transport.writes.filter {
      ["EditListBanner", "DeleteListBanner"].contains($0)
    }
    let before = [.materialOffline, .headerOffline, .headerInvalid].contains(fault)
    let trace = await s.transport.requests.map { $0.url?.lastPathComponent ?? "missing" }.joined(
      separator: ",")
    #expect(
      result.dispatched == !before && writes.count == (before ? 0 : 1), Comment(rawValue: trace))
    if before {
      guard case .notSent = result.outcome else {
        Issue.record("Banner preparation became dispatched")
        return
      }
    } else if [.refusal, .httpRefusal].contains(fault) {
      #expect(result.outcome == .refused([186]))
    } else if [.none, .readFailure, .wrongRead].contains(fault) {
      // The edit's own answer confirms it; read faults no longer touch the write.
      #expect(result.outcome == .confirmed(.ack))
    } else {
      #expect(result.outcome == .unknown)
    }
    let receipt = try await live.pending(listID: "SYNTHETIC-list", owner: s.base.owner)
    if [.none, .readFailure, .wrongRead, .refusal, .httpRefusal].contains(fault) {
      #expect(receipt == nil)
    } else if result.dispatched {
      #expect(receipt?.writeDispatched == true)
    }
  }
  @Test(
    arguments: ["INIT", "APPEND", "FINALIZE", "STATUS"],
    [PostActionFault.refusal, .httpRefusal, .timeout, .connection, .cancelled, .missingACK])
  func uploadFailureNeverDispatchesTheFinalEdit(_ stage: String, _ fault: PostActionFault)
    async throws
  {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    await s.transport.configure(fault, operation: stage)
    if stage == "STATUS" {
      await s.transport.setProcessing([.pending(checkAfterSeconds: 0), .succeeded])
    }
    let live = try source(s)
    let r = await live.changeBanner(
      (try image(s.base.root)), listID: "SYNTHETIC-list", owner: s.base.owner)
    #expect(!r.dispatched)
    guard case .notSent = r.outcome else {
      Issue.record("An upload was counted as final EditListBanner")
      return
    }
    #expect(await s.transport.writes.contains("EditListBanner") == false)
  }
  @Test func pendingProcessingUsesStatusAndMediaIDReceiptBeforeEdit() async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    await s.transport.setProcessing([
      .pending(checkAfterSeconds: 0), .inProgress(checkAfterSeconds: 0), .succeeded,
    ])
    let live = try source(s)
    let result = await live.changeBanner(
      (try image(s.base.root)), listID: "SYNTHETIC-list", owner: s.base.owner)
    #expect(result.outcome == .confirmed(.ack))
    #expect(
      await s.transport.requests.compactMap {
        URLComponents(url: $0.url!, resolvingAgainstBaseURL: false)?.queryItems?.first {
          $0.name == "command"
        }?.value
      } == ["INIT", "APPEND", "FINALIZE", "STATUS", "STATUS"])
    #expect(try await live.pending(listID: "SYNTHETIC-list", owner: s.base.owner) == nil)
  }
  @Test(arguments: [false, true])
  func coldRecoveryReadsWithoutRepeatingUploadOrWrite(_ remove: Bool) async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    await s.transport.configure(.timeout, operation: remove ? "DeleteListBanner" : "EditListBanner")
    if remove { await s.transport.setMedia("SYNTHETIC-old") }
    let live = try source(s)
    let result = await live.changeBanner(
      remove ? nil : (try image(s.base.root)), listID: "SYNTHETIC-list", owner: s.base.owner)
    #expect(result.outcome == .unknown && result.dispatched)
    let before = await s.transport.writes
    await s.transport.configure()
    let journal = ListBannerJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(s.base.root))
    try journal.synchronize([s.base.owner])
    let cold = LiveListBanners(
      context: s.context, journal: journal, wait: try ProcessingWaitPolicy())
    _ = try await cold.read("SYNTHETIC-list", owner: s.base.owner, fresh: true)
    #expect(try await cold.pending(listID: "SYNTHETIC-list", owner: s.base.owner) == nil)
    #expect(await s.transport.writes == before)
  }
  @Test func uploadReceiptMismatchRequiresExplicitUseCurrentAndNeverReuploads() async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    await s.transport.configure(.timeout, operation: "FINALIZE")
    let live = try source(s)
    #expect(
      await live.changeBanner(
        (try image(s.base.root)), listID: "SYNTHETIC-list", owner: s.base.owner
      ).dispatched == false)
    let saved = try #require(try await live.pending(listID: "SYNTHETIC-list", owner: s.base.owner))
    #expect(saved.mediaID == "SYNTHETIC-media" && saved.uploadDispatched && !saved.writeDispatched)
    await s.transport.configure()
    _ = try await live.read("SYNTHETIC-list", owner: s.base.owner, fresh: true)
    #expect(try await live.pending(listID: "SYNTHETIC-list", owner: s.base.owner) != nil)
    let count = await s.transport.writes.count
    _ = await live.changeBanner(
      (try image(s.base.root)), listID: "SYNTHETIC-list", owner: s.base.owner)
    #expect(await s.transport.writes.count == count)
    _ = try await live.useCurrent(listID: "SYNTHETIC-list", owner: s.base.owner)
    #expect(try await live.pending(listID: "SYNTHETIC-list", owner: s.base.owner) == nil)
  }
  /// The editor offers banners only on the account's own list; an answer naming another owner
  /// never confirms the change.
  @Test func aForeignListAnswerDoesNotConfirmTheBanner() async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let file = (try image(s.base.root))
    await s.transport.setOwner("SYNTHETIC-foreign")
    let live = try source(s)
    let result = await live.changeBanner(file, listID: "SYNTHETIC-list", owner: s.base.owner)
    #expect(result.outcome != .confirmed(.ack))
    #expect(await s.transport.writes.filter { $0 == "EditListBanner" }.count <= 1)
  }
  @Test(arguments: ["INIT", "APPEND", "FINALIZE", "STATUS", "EditListBanner"])
  func ownerReplacementAtEveryUploadStageStopsAllLaterWrites(_ stage: String) async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    if stage == "STATUS" {
      await s.transport.setProcessing([.pending(checkAfterSeconds: 0), .succeeded])
    }
    await s.transport.configure(after: { operation, _ in
      if operation == stage { _ = try await s.base.loginAgain() }
    })
    let live = try source(s)
    let result = await live.changeBanner(
      try image(s.base.root), listID: "SYNTHETIC-list", owner: s.base.owner)
    #expect(result.dispatched == (stage == "EditListBanner"))
    if result.dispatched {
      #expect(result.outcome == .unknown)
    } else {
      guard case .notSent = result.outcome else {
        Issue.record("Owner-changed upload became an edited list")
        return
      }
    }
    let edits = await s.transport.writes.filter { $0 == "EditListBanner" }
    #expect(edits.count == (stage == "EditListBanner" ? 1 : 0))
  }
  @Test func noisyBannerUsesOrderedBoundedSegmentsAndCleansEveryBodyFile() async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    try FileManager.default.createDirectory(at: s.base.root, withIntermediateDirectories: true)
    var pixels = [UInt8](repeating: 0, count: 1200 * 400 * 4)
    var seed: UInt64 = 7
    for i in pixels.indices {
      seed = seed &* 6_364_136_223_846_793_005 &+ 1
      pixels[i] = i % 4 == 3 ? 255 : UInt8(truncatingIfNeeded: seed >> 32)
    }
    let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
    let bitmap = try #require(
      unsafe CGImage(
        width: 1200, height: 400, bitsPerComponent: 8, bitsPerPixel: 32,
        bytesPerRow: 4800, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    let file = s.base.root.appendingPathComponent("SYNTHETIC-noisy.png")
    let destination = try #require(
      CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, bitmap, nil)
    #expect(CGImageDestinationFinalize(destination))
    let original = try Data(contentsOf: file)
    #expect(original.count > 512 * 1024)
    let result = await (try source(s)).changeBanner(
      file, listID: "SYNTHETIC-list", owner: s.base.owner)
    #expect(result.outcome == .confirmed(.ack))
    let appends = await s.transport.requests.compactMap { request -> String? in
      let values =
        URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
      return values.first(where: { $0.name == "command" })?.value == "APPEND"
        ? values.first(where: { $0.name == "segment_index" })?.value : nil
    }
    #expect(appends == (0..<((original.count + 512 * 1024 - 1) / (512 * 1024))).map(String.init))
    #expect(try Data(contentsOf: file) == original)
    let remaining =
      FileManager.default.enumerator(at: s.base.root, includingPropertiesForKeys: nil)?.allObjects
      as? [URL] ?? []
    #expect(remaining.filter { $0.pathExtension == "multipart" }.isEmpty)
  }
  @Test(arguments: ["FINALIZE-failed", "STATUS-failed", "deadline"])
  func processingFailureAndDeadlinePreserveTheUploadWithoutEditing(_ mode: String) async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let pending = ProcessingState.pending(checkAfterSeconds: 0)
    await s.transport.setProcessing(
      mode == "FINALIZE-failed"
        ? [.failed] : mode == "STATUS-failed" ? [pending, .failed] : [pending])
    let live = try source(s, deadline: mode == "deadline" ? .milliseconds(1) : .seconds(1))
    let result = await live.changeBanner(
      try image(s.base.root), listID: "SYNTHETIC-list", owner: s.base.owner)
    #expect(!result.dispatched)
    guard case .notSent = result.outcome else {
      Issue.record("Processing failure became a list edit")
      return
    }
    #expect(await s.transport.writes.contains("EditListBanner") == false)
    let receipt = try #require(
      try await live.pending(listID: "SYNTHETIC-list", owner: s.base.owner))
    #expect(receipt.uploadDispatched && receipt.mediaID == "SYNTHETIC-media")
    #expect(!receipt.writePrepared && !receipt.writeDispatched && receipt.temporaryFiles.isEmpty)
    let statuses = await s.transport.requests.filter {
      $0.url?.query?.contains("command=STATUS") == true
    }
    #expect(statuses.count == (mode == "STATUS-failed" ? 1 : 0))
  }
  @Test(arguments: ["FINALIZE", "STATUS"])
  func anotherMediaIdentityNeverReachesTheFinalEdit(_ stage: String) async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    await s.transport.mismatchMedia(on: stage)
    if stage == "STATUS" {
      await s.transport.setProcessing([.pending(checkAfterSeconds: 0), .succeeded])
    }
    let live = try source(s)
    let result = await live.changeBanner(
      try image(s.base.root), listID: "SYNTHETIC-list", owner: s.base.owner)
    #expect(!result.dispatched)
    #expect(await s.transport.writes.contains("EditListBanner") == false)
    #expect(
      try await live.pending(listID: "SYNTHETIC-list", owner: s.base.owner)?.mediaID
        == "SYNTHETIC-media")
  }
  @Test(arguments: ["APPEND", "FINALIZE", "STATUS", "EditListBanner"])
  func cancellationBeforeEachNextStageDoesNotDispatchIt(_ stage: String) async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let preceding = [
      "APPEND": "INIT", "FINALIZE": "APPEND",
      "STATUS": "FINALIZE", "EditListBanner": "FINALIZE",
    ][stage]!
    if stage == "STATUS" {
      await s.transport.setProcessing([.pending(checkAfterSeconds: 0), .succeeded])
    }
    // Reads may run in a shared flight task, so the change's own task is cancelled.
    let change = Mutex<Task<PostActionResult<ListAppearanceRead>, Never>?>(nil)
    await s.transport.configure(after: { op, _ in
      if op == preceding { change.withLock { $0?.cancel() } }
    })
    let file = try image(s.base.root)
    let live = try source(s)
    let start = TestSuspension()
    let task = Task {
      try? await start.wait()
      return await live.changeBanner(file, listID: "SYNTHETIC-list", owner: s.base.owner)
    }
    change.withLock { $0 = task }
    start.release()
    let result = await task.value
    #expect(!result.dispatched)
    guard case .notSent = result.outcome else {
      Issue.record("Cancelled preparation became a list edit")
      return
    }
    let operations = await s.transport.requests.map { request in
      URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?
        .first { $0.name == "command" }?.value ?? request.url!.lastPathComponent
    }
    #expect(!operations.contains(stage))
    let receipt = try await live.pending(listID: "SYNTHETIC-list", owner: s.base.owner)
    #expect(receipt != nil)
    #expect(receipt?.writeDispatched != true)
  }
}
