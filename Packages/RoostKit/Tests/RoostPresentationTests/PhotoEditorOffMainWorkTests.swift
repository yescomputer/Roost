import CoreGraphics
import Dispatch
import Foundation
import ImageIO
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import RoostUI

/// Fail inside the journal so it can retire the live handle while preserving its receipt.
private final class BannerRemovalFault: ListBannerFileIO {
  private let io = SystemListBannerFileIO()
  let enabled = Mutex(false)

  func save(_ data: Data, to file: URL) throws {
    try io.save(data, to: file)
  }

  func remove(_ file: URL) throws {
    if enabled.withLock({ $0 }) { throw CocoaError(.fileWriteNoPermission) }
    try io.remove(file)
  }
}

private final class RecordingBannerFiles: ListBannerFileStoring {
  private struct Hold: Sendable {
    let entered: AsyncStream<Void>.Continuation
    let release: DispatchSemaphore
  }

  private struct State: Sendable {
    var beginOnMain: [Bool] = []
    var withDirectoryOnMain: [Bool] = []
    var discardOnMain: [Bool] = []
    var holdNextWithDirectory: Hold?
  }

  private let journal: ListBannerFileJournal
  private let state = Mutex(State())

  init(journal: ListBannerFileJournal) {
    self.journal = journal
  }

  func armWithDirectoryHold() -> (entered: AsyncStream<Void>, release: DispatchSemaphore) {
    let stream = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let release = DispatchSemaphore(value: 0)
    state.withLock {
      $0.holdNextWithDirectory = Hold(entered: stream.continuation, release: release)
    }
    return (stream.stream, release)
  }

  var beginOnMain: [Bool] { state.withLock { $0.beginOnMain } }
  var withDirectoryOnMain: [Bool] { state.withLock { $0.withDirectoryOnMain } }
  var discardOnMain: [Bool] { state.withLock { $0.discardOnMain } }

  func begin(owner: AccountRef) throws -> UUID {
    let ranOnMain = Thread.isMainThread
    state.withLock { $0.beginOnMain.append(ranOnMain) }
    return try journal.begin(owner: owner)
  }

  func withDirectory<Value>(
    _ id: UUID, owner: AccountRef, operation: (URL) throws -> Value
  ) throws -> Value {
    let ranOnMain = Thread.isMainThread
    let hold = state.withLock { state -> Hold? in
      state.withDirectoryOnMain.append(ranOnMain)
      let armed = state.holdNextWithDirectory
      state.holdNextWithDirectory = nil
      return armed
    }
    return try journal.withDirectory(id, owner: owner) { directory in
      if let hold {
        hold.entered.yield()
        let result = hold.release.wait(timeout: .now() + 30)
        guard result == .success else { throw CocoaError(.fileReadUnknown) }
      }
      return try operation(directory)
    }
  }

  func discard(_ id: UUID, owner: AccountRef) throws {
    let ranOnMain = Thread.isMainThread
    state.withLock { $0.discardOnMain.append(ranOnMain) }
    try journal.discard(id, owner: owner)
  }
}

private actor AsyncPause {
  private var continuation: CheckedContinuation<Void, Never>?
  private var waiters: [CheckedContinuation<Void, Never>] = []
  private var entered = false

  func pause() async {
    await withCheckedContinuation { continuation in
      self.continuation = continuation
      entered = true
      for waiter in waiters { waiter.resume() }
      waiters = []
    }
  }

  func waitUntilEntered() async {
    if entered { return }
    await withCheckedContinuation { waiters.append($0) }
  }

  func resume() {
    continuation?.resume()
    continuation = nil
  }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct PhotoEditorOffMainWorkTests {
  private let owner = AccountRef(
    id: AccountID(userID: "photo-editor-off-main"), sessionGeneration: 1)

  private func writePNG(
    to file: URL, width: Int, height: Int, red: CGFloat = 0.2
  ) throws {
    let context = try #require(
      unsafe CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: red, green: 0.4, blue: 0.7, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let destination = try #require(
      CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
    try #require(CGImageDestinationFinalize(destination))
  }

  @Test func listBannerSessionRunsJournalIOOffMainActorAndClosesWithoutWaitingForCropLock()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = root.appendingPathComponent("banner.png")
    try writePNG(to: source, width: 1200, height: 400)

    let journal = ListBannerFileJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    let files = RecordingBannerFiles(journal: journal)
    let session = ListBannerEditorSession()
    var cleanupFailures = 0

    let pendingSelectTask = session.selectFile(
      source, securityScoped: false, files: files, owner: owner,
      onCleanupFailure: { cleanupFailures += 1 })
    let selectTask = try #require(pendingSelectTask)
    await selectTask.value

    let staged = try #require(session.file)
    #expect(session.source?.width == 1200 && session.source?.height == 400)
    #expect(!session.preparing && !session.failed && cleanupFailures == 0)
    let permissions =
      try FileManager.default.attributesOfItem(atPath: staged.path)[.posixPermissions] as? Int
    #expect(permissions == 0o600)
    #expect(!files.beginOnMain.isEmpty && files.beginOnMain.allSatisfy { !$0 })
    #expect(!files.withDirectoryOnMain.isEmpty && files.withDirectoryOnMain.allSatisfy { !$0 })

    // Hold `ListBannerFileJournal`'s mutex inside `withDirectory` during prepare, then close on
    // MainActor. `close()` must return immediately rather than blocking MainActor on the lock.
    let hold = files.armWithDirectoryHold()
    var entered = hold.entered.makeAsyncIterator()
    var handoffCalled = false
    let pendingSaveTask = session.save(owner: owner) { _ in handoffCalled = true }
    let saveTask = try #require(pendingSaveTask)
    _ = await entered.next()

    let closeTask = session.close()
    hold.release.signal()
    await saveTask.value
    await closeTask.value

    #expect(!handoffCalled)
    #expect(cleanupFailures == 0)
    #expect(!files.discardOnMain.isEmpty && files.discardOnMain.allSatisfy { !$0 })
    #expect(try journal.pendingIDs().isEmpty)
  }

  @Test func listBannerSessionKeepsPreparedFileDuringSaveHandoffAndReportsCleanupFailure()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = root.appendingPathComponent("handoff.png")
    try writePNG(to: source, width: 1200, height: 400)

    let fault = BannerRemovalFault()
    let journal = ListBannerFileJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(root), io: fault)
    let files = RecordingBannerFiles(journal: journal)
    let session = ListBannerEditorSession()
    var cleanupFailures = 0

    let pendingSelectTask = session.selectBytes(
      try Data(contentsOf: source), fileExtension: "png", files: files, owner: owner,
      onCleanupFailure: { cleanupFailures += 1 })
    let selectTask = try #require(pendingSelectTask)
    await selectTask.value

    let pause = AsyncPause()
    var handedOffFile: URL?
    let pendingSaveTask = session.save(owner: owner) { prepared in
      handedOffFile = prepared
      await pause.pause()
    }
    let saveTask = try #require(pendingSaveTask)
    await pause.waitUntilEntered()

    let prepared = try #require(handedOffFile)
    let closeTask = session.close()
    // The prepared banner must remain readable until the handed-off upload call returns.
    #expect(FileManager.default.fileExists(atPath: prepared.path))
    try ListBannerPreparation.validate(prepared)

    fault.enabled.withLock { $0 = true }
    await pause.resume()
    await saveTask.value
    await closeTask.value

    #expect(cleanupFailures == 1 && session.cleanupFailed)
    #expect(files.discardOnMain.allSatisfy { !$0 })
    #expect(try journal.pendingIDs().count == 1)

    // Clear fault so recovery can clean the durable journal record.
    fault.enabled.withLock { $0 = false }
    #expect(try journal.retryPending() == 0)
    #expect(try journal.pendingIDs().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: prepared.path))
  }

  @Test func listBannerRapidSwitchAndPickedPhotoValidationAvoidStaleWritesAndLeaks() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let photoA = root.appendingPathComponent("a.png")
    let photoB = root.appendingPathComponent("b.png")
    try writePNG(to: photoA, width: 600, height: 200, red: 0.1)
    try writePNG(to: photoB, width: 1200, height: 400, red: 0.8)

    let symlink = root.appendingPathComponent("link.png")
    try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: photoA)
    await #expect(throws: PhotoPreparationError.unreadableImage) {
      _ = try await ListBannerEditorWork.readPickedPhoto(symlink)
    }
    let payloadB = try await ListBannerEditorWork.readPickedPhoto(photoB)
    #expect(payloadB.fileExtension == "png" && !payloadB.bytes.isEmpty)

    let journal = ListBannerFileJournal(root: try ApplicationSupportRoot.temporaryForTesting(root))
    let files = RecordingBannerFiles(journal: journal)
    let session = ListBannerEditorSession()
    var cleanupFailures = 0

    let hold = files.armWithDirectoryHold()
    var entered = hold.entered.makeAsyncIterator()
    let pendingTaskA = session.selectFile(
      photoA, securityScoped: false, files: files, owner: owner,
      onCleanupFailure: { cleanupFailures += 1 })
    let taskA = try #require(pendingTaskA)
    _ = await entered.next()

    // Rapid switch while A has already claimed a journal ID and is copying inside `withDirectory`.
    let pendingTaskB = session.selectPickedPhoto(
      files: files, owner: owner,
      onCleanupFailure: { cleanupFailures += 1 },
      load: { payloadB })
    let taskB = try #require(pendingTaskB)
    hold.release.signal()
    await taskA.value
    await taskB.value

    #expect(session.source?.width == 1200 && session.source?.height == 400)
    #expect(!session.preparing && !session.failed && cleanupFailures == 0)
    #expect(try journal.pendingIDs().count == 1)

    await session.close().value
    #expect(try journal.pendingIDs().isEmpty)
    #expect(files.beginOnMain.allSatisfy { !$0 })
    #expect(files.withDirectoryOnMain.allSatisfy { !$0 })
    #expect(files.discardOnMain.allSatisfy { !$0 })
  }

  @Test func profilePhotoSessionCleansCancelledPickerTransferAndPreservesSaveHandoff() async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let photoA = root.appendingPathComponent("avatar-a.png")
    let photoB = root.appendingPathComponent("avatar-b.png")
    try writePNG(to: photoA, width: 300, height: 300, red: 0.2)
    try writePNG(to: photoB, width: 600, height: 600, red: 0.9)

    let copiedA = try await ProfilePhotoEditorWork.copyPickedPhoto(photoA)
    let copiedPermissions =
      try FileManager.default.attributesOfItem(atPath: copiedA.path)[.posixPermissions] as? Int
    #expect(copiedPermissions == 0o600)

    let workDir = root.appendingPathComponent("profile-editor-work")
    let session = ProfilePhotoEditorSession(directory: workDir)
    let loadPause = AsyncPause()

    // Selection A returns a temporary picked file AFTER selection B cancels it.
    let pendingTaskA = session.selectPickedPhoto {
      await loadPause.pause()
      return copiedA
    }
    let taskA = try #require(pendingTaskA)
    await loadPause.waitUntilEntered()

    let taskB = try #require(session.selectFile(photoB, securityScoped: false))
    await loadPause.resume()
    await taskA.value
    await taskB.value

    #expect(!FileManager.default.fileExists(atPath: copiedA.path))
    #expect(session.source?.width == 600 && session.source?.height == 600)
    #expect(!session.preparing && !session.failed)
    let activeFile = try #require(session.file)
    #expect(FileManager.default.fileExists(atPath: activeFile.path))

    let savePause = AsyncPause()
    var handedOffFile: URL?
    let pendingSaveTask = session.save(slot: .avatar) { prepared in
      handedOffFile = prepared
      await savePause.pause()
    }
    let saveTask = try #require(pendingSaveTask)
    await savePause.waitUntilEntered()

    let prepared = try #require(handedOffFile)
    let closeTask = session.close()
    #expect(FileManager.default.fileExists(atPath: prepared.path))
    try ProfilePhotoPreparation.validate(prepared, slot: .avatar)

    await savePause.resume()
    await saveTask.value
    await closeTask.value

    #expect(!FileManager.default.fileExists(atPath: workDir.path))
  }
}
