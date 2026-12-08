import Foundation
import RoostAppleBridges
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import RoostText
import Synchronization
import Testing

@testable import RoostUI

actor PermissionFiles: FileDownloading {
  var calls = 0
  var failNext = false
  func failOnce() { failNext = true }
  var afterFile: @Sendable () async throws -> Void = {}
  func hold(_ hook: @escaping @Sendable () async throws -> Void) { afterFile = hook }
  func download(_ url: URL, to destination: URL, maximumBytes: Int64) async throws -> DownloadedFile
  {
    calls += 1
    if failNext {
      failNext = false
      throw URLError(.networkConnectionLost)
    }
    let data = Data([0, 0, 0, 24]) + Data("ftypisom".utf8) + Data(count: 12)
    try data.write(to: destination)
    try await afterFile()
    return DownloadedFile(url: destination, byteCount: Int64(data.count), contentType: "video/mp4")
  }
}
actor PermissionPhotos: PhotoLibrarySaving {
  var saved = 0
  func authorization() -> PhotoSaveAuthorization { .allowed }
  func requestAuthorization() -> PhotoSaveAuthorization { .allowed }
  func save(_ file: URL, as kind: MediaSaveKind) { saved += 1 }
}
@MainActor @Suite(.timeLimit(.minutes(2))) struct MediaPermissionExecutionTests {
  let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-owner"), sessionGeneration: 1)
  let post = PostIdentity(postID: "SYNTHETIC-post")
  func media(_ id: String, _ allowed: Bool?) -> Media {
    Media(
      id: .remote(id), kind: .video, previewURL: URL(string: "https://example.invalid/a.jpg"),
      alt: nil, width: 20, height: 20, durationMilliseconds: nil,
      variants: [
        .init(
          url: URL(string: "https://example.invalid/" + id + ".mp4")!, contentType: "video/mp4",
          bitrate: nil)
      ],
      allowDownload: allowed, downloadPermissionIsComplete: true)
  }
  func put(
    _ media: [Media], store: TimelineStore, binding: TimelineBinding, sensitive: Bool = false
  ) async throws {
    let ticket = try await store.begin(.refresh, binding: binding)
    var p = PostPatch(id: post)
    p.author = .value(.init(userID: owner.id.userID))
    p.content = .value(
      .plain(TextDocument(rawText: "SYNTHETIC", textRevision: "1", indexUnit: .unicodeScalar)))
    p.media = .value(media)
    p.possiblySensitive = .value(sensitive)
    p.sensitiveReadComplete = true
    var delta = EntityDelta()
    delta.posts = [p]
    delta.postViewers = [
      PostViewerPatch(account: owner.id, post: post, fields: [:], visibility: .value(.visible))
    ]
    let entry = TimelineEntry(
      id: EntryIdentity(query: binding.query, entryID: "SYNTHETIC-entry"), sortIndex: "1",
      content: .item(.post(.present(post), repost: nil)))
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: binding.query,
          direction: .refresh, instructions: [.add([entry])]), issues: []), ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
  }
  @Test(arguments: ["save", "file", "batch", "retry"], [Bool?.some(true), .some(false), nil])
  func everyExportIgnoresTheRemoteDownloadFlag(_ route: String, _ allowed: Bool?) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = PermissionFiles()
    let photos = PermissionPhotos()
    let saver = MediaSaver(downloader: files, library: photos, directory: root)
    let item = media("SYNTHETIC", allowed)
    if route == "save" {
      _ = try await saver.save(item, owner: owner, post: post)
    } else if route == "file" {
      let file = try await saver.prepare(item, owner: owner, post: post)
      file.close()
    } else {
      let batch = MediaSaveBatch(owner: owner, media: [item], post: post)
      batch.save([item.id], using: saver)
      try await waitForObservation { !batch.running }
      if route == "retry" {
        batch.save([item.id], using: saver, failuresOnly: true)
        try await waitForObservation { !batch.running }
      }
      #expect(batch.savedCount == 1)
    }
    #expect(await files.calls == 1)
    #expect(await photos.saved == (route == "file" ? 0 : 1))
  }
  @Test(arguments: [false, true]) func flagChangeAfterDownloadDoesNotBlockPhotosOrFileDelivery(
    _ fileOnly: Bool
  ) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let binding = try await store.bind(
      slotID: UUID(), query: QueryIdentity(account: owner.id, timeline: .post, owner: post.postID),
      account: owner)
    let item = media("SYNTHETIC", true)
    try await put([item], store: store, binding: binding)
    let validator = MediaAccessValidator(
      store: store, settings: { _ in nil }, validateOwner: { _ in })
    let files = PermissionFiles()
    let photos = PermissionPhotos()
    let entered = TestEvents<Void>()
    let gate = TestSuspension()
    await files.hold {
      entered.send(())
      try await gate.wait()
    }
    let saver = MediaSaver(
      downloader: files, library: photos, directory: root,
      validateMedia: { try await validator.download($0, post: $1, owner: $2) })
    let job = Task {
      if fileOnly {
        let file = try await saver.prepare(item, owner: owner, post: post)
        file.close()
      } else {
        _ = try await saver.save(item, owner: owner, post: post)
      }
    }
    _ = try await entered.next()
    try await put([media("SYNTHETIC", false)], store: store, binding: binding)
    gate.release()
    try await job.value
    #expect(await photos.saved == (fileOnly ? 0 : 1))
    #expect((try? FileManager.default.contentsOfDirectory(atPath: root.path()).count) ?? 0 == 0)
  }
  @Test func mixedFlagsAllSaveAndRetryDoesNotRepeatSuccessfulItems() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let files = PermissionFiles()
    let photos = PermissionPhotos()
    let binding = try await store.bind(
      slotID: UUID(), query: QueryIdentity(account: owner.id, timeline: .post, owner: post.postID),
      account: owner)
    let items = [media("allowed", true), media("denied", false), media("unknown", nil)]
    try await put(items, store: store, binding: binding)
    let validator = MediaAccessValidator(
      store: store, settings: { _ in nil }, validateOwner: { _ in })
    let saver = MediaSaver(
      downloader: files, library: photos, directory: root,
      validateMedia: { try await validator.download($0, post: $1, owner: $2) })
    let batch = MediaSaveBatch(owner: owner, media: items, post: post)
    batch.save(items.map(\.id), using: saver)
    try await waitForObservation { !batch.running }
    #expect(batch.savedCount == 3 && batch.failedCount == 0)
    batch.save(items.map(\.id), using: saver, failuresOnly: true)
    try await waitForObservation { !batch.running }
    #expect(await files.calls == 3)
    #expect(await photos.saved == 3)
  }
}

extension MediaPermissionExecutionTests {
  @Test func flagChangeBetweenValidationReadsDoesNotCancelTheDownload() async throws {
    let store = TimelineStore()
    let binding = try await store.bind(
      slotID: UUID(),
      query: QueryIdentity(account: owner.id, timeline: .post, owner: post.postID), account: owner)
    let item = media("SYNTHETIC", true)
    try await put([item], store: store, binding: binding)
    let calls = Mutex(0)
    let validator = MediaAccessValidator(
      store: store,
      settings: { _ in
        let call = calls.withLock {
          $0 += 1
          return $0
        }
        if call == 2 {
          do { try await put([media("SYNTHETIC", false)], store: store, binding: binding) } catch {
            Issue.record(error)
          }
        }
        return nil
      }, validateOwner: { _ in })
    try await validator.download(item, post: post, owner: owner)
    #expect(
      try await store.mediaProjection(post, owner: owner)?.post.media?.first?.allowDownload == false
    )
  }

  @Test func aSettingChangedDuringValidationCannotAuthorizeWithTheEarlierAllowSnapshot()
    async throws
  {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let owner = s.base.owner
    let source = LiveSensitiveMediaSettings(
      context: s.context,
      journal: SensitiveSettingsJournal(
        root: try ApplicationSupportRoot.temporaryForTesting(s.base.root)))
    let model = SensitiveMediaSettingsModel(source: source, owner: owner)
    await model.load()
    await model.change(true)
    #expect(model.value?.displaySensitiveMedia == true)
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: post.postID)
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    var p = PostPatch(id: post)
    p.author = .value(.init(userID: owner.id.userID))
    p.content = .value(
      .plain(TextDocument(rawText: "SYNTHETIC", textRevision: "1", indexUnit: .unicodeScalar)))
    p.possiblySensitive = .value(true)
    p.media = .value([media("SYNTHETIC", true)])
    var delta = EntityDelta()
    delta.posts = [p]
    delta.postViewers = [
      PostViewerPatch(account: owner.id, post: post, fields: [:], visibility: .value(.visible))
    ]
    let entry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "SYNTHETIC"), sortIndex: "1",
      content: .item(.post(.present(post), repost: nil)))
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(query: query, direction: .refresh, instructions: [.add([entry])]),
        issues: []), ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
    let calls = Mutex(0)
    let validator = MediaAccessValidator(
      store: store, settings: { await model.settings(for: $0) },
      validateOwner: { owner in
        try await s.base.accounts.validateImageAccess(owner)
        let call = calls.withLock {
          $0 += 1
          return $0
        }
        if call == 2 { await model.change(false) }
      })
    await #expect(throws: PostManagementError.unavailable) {
      try await validator.access(post: post, owner: owner)
    }
    #expect(model.value?.displaySensitiveMedia == false)
  }
}
