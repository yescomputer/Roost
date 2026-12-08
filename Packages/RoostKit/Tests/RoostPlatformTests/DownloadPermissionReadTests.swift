import Foundation
import RoostAppleBridges
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostPersistence
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import Synchronization
import Testing

@testable import RoostUI

@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct DownloadPermissionReadTests {
  private let post = PostIdentity(postID: "SYNTHETIC-post")
  private func setup(_ s: PostActionsTestSystem, ids: [String] = ["SYNTHETIC-video"])
    async throws -> (TimelineReader, [Media])
  {
    await s.transport.configureVideos(nil, ids: ids)
    let reader = TimelineReader(
      store: s.store, cache: try TimelineFileCache(root: s.base.root),
      source: LiveTimelineDataSource(context: s.context, catalog: ReviewedTimelineCatalog()),
      permissionSource: LiveTimelineDataSource(
        context: s.context, catalog: DownloadPermissionCatalog()))
    let binding = try await reader.open(
      slotID: UUID(),
      query: QueryIdentity(account: s.base.owner.id, timeline: .post, owner: post.postID),
      account: s.base.owner)
    _ = try await reader.load(.refresh, binding: binding)
    let items = try #require(try await reader.snapshot(binding).posts[post]?.post.media)
    #expect(items.count == ids.count && items.allSatisfy { $0.allowDownload == nil })
    // Keep the original page bound so the entity is retained throughout the save.
    return (reader, items)
  }
  private func saver(
    _ s: PostActionsTestSystem, _ reader: TimelineReader,
    files: PermissionFiles, photos: PermissionPhotos
  ) -> MediaSaver {
    let validator = MediaAccessValidator(
      store: s.store, settings: { _ in nil },
      validateOwner: { try await s.base.accounts.validateImageAccess($0) })
    return MediaSaver(
      downloader: files, library: photos, directory: s.base.root.appendingPathComponent("saves"),
      validateMedia: { try await validator.download($0, post: $1, owner: $2) },
      validateOwner: { try await s.base.accounts.validateImageAccess($0) },
      checkDownloadPermission: {
        try await validator.resolveDownloadPermission($0, post: $1, owner: $2)
      })
  }
  private func execute(
    _ route: String, media: Media, s: PostActionsTestSystem,
    saver: MediaSaver, batch: MediaSaveBatch
  ) async -> MediaSaveFailure? {
    do {
      if route == "file" {
        let sharing = MediaShareModel()
        sharing.prepare(media, owner: s.base.owner, post: post, saver: saver) { true }
        try await waitForObservation { !sharing.preparing }
        if sharing.file == nil { return sharing.failure ?? .contentRestricted }
        sharing.finished()
      } else if route == "single" {
        _ = try await saver.save(media, owner: s.base.owner, post: post)
      } else {
        batch.save([media.id], using: saver, failuresOnly: route == "retry")
        try await waitForObservation { !batch.running }
        if case .failed(let error) = batch.states[media.id] { return error }
        if case .cancelled = batch.states[media.id] { return .contentRestricted }
      }
      return nil
    } catch { return (error as? MediaSaveFailure) ?? .contentRestricted }
  }
  @Test(arguments: ["single", "batch", "retry", "file"], ["allow", "deny", "missing", "failure"])
  func downloadsDoNotReadOrGateOnTheRemoteFlag(_ route: String, _ answer: String) async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let (reader, items) = try await setup(s)
    let media = try #require(items.first)
    let files = PermissionFiles()
    let photos = PermissionPhotos()
    let saver = saver(s, reader, files: files, photos: photos)
    let batch = MediaSaveBatch(owner: s.base.owner, media: items, post: post)
    if route == "retry" {
      await files.failOnce()
      batch.save([media.id], using: saver)
      try await waitForObservation { !batch.running }
      #expect(batch.failedCount == 1)
    }
    await s.transport.configureVideoReadFailure(answer == "failure")
    await s.transport.configureVideos(answer == "allow" ? true : answer == "deny" ? false : nil)
    let before = await s.transport.readCount
    let fileCalls = await files.calls
    #expect(await execute(route, media: media, s: s, saver: saver, batch: batch) == nil)
    #expect(await s.transport.readCount == before)
    #expect(await files.calls == fileCalls + 1)
    #expect(await photos.saved == (route == "file" ? 0 : 1))
    #expect(
      try await s.store.mediaProjection(post, owner: s.base.owner)?.post.media?.first?.allowDownload
        == nil)
    #expect(await s.transport.writes == 0)
  }
  @Test(arguments: ["single", "batch", "retry", "file"])
  func changedAccountStillCannotDownload(_ route: String) async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let (reader, items) = try await setup(s)
    let files = PermissionFiles()
    let photos = PermissionPhotos()
    let saver = saver(s, reader, files: files, photos: photos)
    let batch = MediaSaveBatch(owner: s.base.owner, media: items, post: post)
    if route == "retry" {
      await files.failOnce()
      batch.save([items[0].id], using: saver)
      try await waitForObservation { !batch.running }
    }
    let calls = await files.calls
    _ = try await s.base.loginAgain()
    #expect(await execute(route, media: items[0], s: s, saver: saver, batch: batch) != nil)
    #expect(await files.calls == calls)
    #expect(await photos.saved == 0)
  }
  @Test func batchDownloadsUnknownFlagsWithoutAdditionalDetailRequests() async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let (reader, items) = try await setup(s, ids: ["SYNTHETIC-a", "SYNTHETIC-b", "SYNTHETIC-c"])
    let files = PermissionFiles()
    let photos = PermissionPhotos()
    let saver = saver(s, reader, files: files, photos: photos)
    let reads = await s.transport.readCount
    let batch = MediaSaveBatch(owner: s.base.owner, media: items, post: post)
    batch.save(items.map(\.id), using: saver)
    try await waitForObservation { !batch.running }
    #expect(batch.savedCount == 3 && batch.failedCount == 0)
    #expect(await s.transport.readCount == reads)
    #expect(await files.calls == 3)
    #expect(await photos.saved == 3)
  }
  @Test(arguments: ["post", "media"])
  func explicitMetadataReadStillMatchesFocalAndMedia(_ mismatch: String) async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let (reader, items) = try await setup(s)
    if mismatch == "post" { await s.transport.configureDetailPost("SYNTHETIC-wrong-post") }
    await s.transport.configureVideos(
      true, ids: mismatch == "media" ? ["SYNTHETIC-wrong-media"] : ["SYNTHETIC-video"])
    await #expect(throws: MediaDownloadPermissionError.readFailed) {
      try await reader.readDownloadPermission(post: post, media: items[0].id, owner: s.base.owner)
    }
  }
}
