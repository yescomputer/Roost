import Foundation
import Observation
import RoostAppleBridges
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostNetworking
import RoostPlatform
import RoostProtocol
import SwiftUI
import Testing

@testable import RoostUI

private actor BatchFiles: FileDownloading {
  private(set) var counts: [String: Int] = [:]
  private var held: CheckedContinuation<Void, Never>?
  func download(_ url: URL, to destination: URL, maximumBytes: Int64) async throws -> DownloadedFile
  {
    let id = url.deletingPathExtension().lastPathComponent
    counts[id, default: 0] += 1
    if id == "b", counts[id] == 1 { throw URLError(.cannotConnectToHost) }
    if id == "d" {
      await withCheckedContinuation { held = $0 }
      try Task.checkCancellation()
    }
    let data = Data([0, 0, 0, 24]) + Data("ftypisom".utf8) + Data(count: 12)
    try data.write(to: destination)
    return DownloadedFile(url: destination, byteCount: Int64(data.count), contentType: "video/mp4")
  }
  func release() {
    held?.resume()
    held = nil
  }
}
private actor BatchLibrary: PhotoLibrarySaving {
  private(set) var saved = 0
  func authorization() -> PhotoSaveAuthorization { .allowed }
  func requestAuthorization() -> PhotoSaveAuthorization { .allowed }
  func save(_ file: URL, as kind: MediaSaveKind) { saved += 1 }
}
private actor CommittingBatchLibrary: PhotoLibrarySaving {
  private let stream = AsyncStream<URL>.makeStream()
  private var completion: CheckedContinuation<Void, Never>?
  private(set) var calls = 0
  func authorization() -> PhotoSaveAuthorization { .allowed }
  func requestAuthorization() -> PhotoSaveAuthorization { .allowed }
  func save(_ file: URL, as kind: MediaSaveKind) async {
    calls += 1
    stream.continuation.yield(file)
    await withCheckedContinuation { completion = $0 }
  }
  func starts() -> AsyncStream<URL> { stream.stream }
  func finish() {
    completion?.resume()
    completion = nil
  }
}
@MainActor struct MediaBatchTests {
  private let owner = AccountRef(id: AccountID(userID: "synthetic-a"), sessionGeneration: 1)
  private func media(_ id: String) -> Media {
    Media(
      id: .remote(id), kind: .animatedGIF, previewURL: nil, alt: id, width: nil, height: nil,
      durationMilliseconds: nil,
      variants: [
        .init(
          url: URL(string: "https://example.invalid/\(id).mp4")!, contentType: "video/mp4",
          bitrate: nil)
      ])
  }
  private func idle(_ batch: MediaSaveBatch) async {
    while batch.running {
      let updates = AsyncStream<Void>.makeStream()
      withObservationTracking {
        _ = batch.running
      } onChange: {
        updates.continuation.yield(())
        updates.continuation.finish()
      }
      for await _ in updates.stream { break }
    }
  }
  @Test(.timeLimit(.minutes(1)))
  func partialBatchRetriesOnlyFailedWithoutRepeatingSavedOrCancelled() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = BatchFiles()
    let library = BatchLibrary()
    let saver = MediaSaver(downloader: files, library: library, directory: root)
    let items = ["a", "b", "c", "d"].map(media)
    let batch = MediaSaveBatch(owner: owner, media: items)
    batch.save(items.map(\.id), using: saver)
    while await files.counts["d"] == nil { await Task.yield() }
    batch.cancel()
    await files.release()
    await idle(batch)
    #expect(batch.savedCount == 2 && batch.failedCount == 1)
    #expect(batch.states[.remote("d")] == .cancelled)
    batch.save(items.map(\.id), using: saver, failuresOnly: true)
    await idle(batch)
    #expect(batch.savedCount == 3 && batch.failedCount == 0)
    #expect(await files.counts == ["a": 1, "b": 2, "c": 1, "d": 1])
    #expect(await library.saved == 3)
    #expect(batch.states[.remote("d")] == .cancelled)
  }
  @Test(.timeLimit(.minutes(1)))
  func accountSwitchDuringCommitWaitsAndNeverMakesSavedItemRetryable() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = CommittingBatchLibrary()
    var events = await library.starts().makeAsyncIterator()
    let saver = MediaSaver(downloader: BatchFiles(), library: library, directory: root)
    let operations = MediaOperations(owner: owner)
    let batch = operations.batch(owner: owner, post: nil, media: [media("a"), media("c")])
    batch.save([.remote("a"), .remote("c")], using: saver)
    let file = try #require(await events.next())
    operations.invalidate()
    #expect(batch.running && batch.cancelling)
    #expect(FileManager.default.fileExists(atPath: file.path))
    await library.finish()
    await idle(batch)
    #expect(batch.savedCount == 1 && batch.states[.remote("c")] == .cancelled)
    batch.save([.remote("a")], using: saver, failuresOnly: true)
    #expect(!batch.running)
    #expect(await library.calls == 1)
    #expect(!FileManager.default.fileExists(atPath: file.path))
  }

  @Test(.timeLimit(.minutes(1))) func savingAnotherQualityDoesNotRepeatASuccessfulFile()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = BatchFiles()
    let library = BatchLibrary()
    let saver = MediaSaver(downloader: files, library: library, directory: root)
    let low = URL(string: "https://example.invalid/a.mp4")!
    let high = URL(string: "https://example.invalid/c.mp4")!
    let item = Media(
      id: .remote("quality"), kind: .video, previewURL: nil, alt: nil,
      width: nil, height: nil, durationMilliseconds: nil,
      variants: [
        .init(url: low, contentType: "video/mp4", bitrate: 100),
        .init(url: high, contentType: "video/mp4", bitrate: 200),
      ], allowDownload: true)
    let batch = MediaSaveBatch(owner: owner, media: [item])
    batch.select(.video(low), for: item.id)
    batch.save([item.id], using: saver)
    await idle(batch)
    batch.select(.best, for: item.id)
    #expect(batch.states[item.id] == .pending)
    batch.save([item.id], using: saver)
    await idle(batch)
    batch.select(.video(low), for: item.id)
    #expect(batch.savedCount == 1)
    batch.save([item.id], using: saver)
    #expect(!batch.running)
    #expect(await files.counts == ["a": 1, "c": 1])
    #expect(await library.saved == 2)
  }

  @Test func gallerySnapshotSelectionTracksDynamicZoomOriginAndRespectsScopeInvalidation() {
    let a = media("a")
    let b = media("b")
    let scope = ReadingZoomScope(owner: owner)
    let post = PostIdentity(postID: "post")
    let entry = EntryIdentity(
      query: QueryIdentity(account: owner.id, timeline: .home), entryID: "placement")
    let origin = GalleryZoomOrigin(
      page: scope.id, owner: owner, entry: entry, child: "child", post: post,
      carouselMediaIDs: [a.id, b.id], scope: scope)
    let item = GalleryItem(
      media: b, owner: owner, zoomOrigin: origin, collection: [a, b, a], post: post)
    #expect(item.collection.map(\.id) == [a.id, b.id] && item.index == 1)
    #expect(item.currentZoomIdentity?.content == .media(b.id))
    item.move(by: -1)
    #expect(item.media.id == a.id && item.currentZoomIdentity?.content == .media(a.id))
    item.move(by: -1)
    #expect(item.index == 0)
    scope.invalidate()
    #expect(item.zoomOrigin?.isValid(for: owner, reduceMotion: false) == false)
    #expect(GalleryItem(media: a, owner: owner).zoomOrigin == nil)
    #expect(GalleryItem(media: a, owner: owner).currentZoomIdentity == nil)
  }
  @Test func batchResultsSurviveGalleryReopenAndRemainIsolatedAcrossAccounts() async throws {
    let operations = MediaOperations(owner: owner)
    let other = AccountRef(id: AccountID(userID: "synthetic-b"), sessionGeneration: 1)
    let first = operations.batch(
      owner: owner, post: PostIdentity(postID: "post"), media: [media("a")])
    let reopened = operations.batch(
      owner: owner, post: PostIdentity(postID: "post"), media: [media("a")])
    #expect(first === reopened)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = BatchFiles()
    let library = BatchLibrary()
    let saver = MediaSaver(downloader: files, library: library, directory: root)
    first.save([.remote("a")], using: saver)
    await idle(first)
    let refreshed = operations.batch(
      owner: owner, post: PostIdentity(postID: "post"), media: [media("a"), media("c")])
    #expect(refreshed === first && refreshed.states[.remote("c")] == .pending)
    refreshed.save([.remote("a"), .remote("c")], using: saver)
    await idle(refreshed)
    #expect(await files.counts == ["a": 1, "c": 1])
    #expect(await library.saved == 2)
    let otherOperations = MediaOperations(owner: other)
    let second = otherOperations.batch(
      owner: other, post: PostIdentity(postID: "post"), media: [media("a")])
    #expect(first !== second && second.savedCount == 0)
  }

  @Test(.timeLimit(.minutes(1)))
  func lateSharePreparationWithLostOwnerReleasesFileAndEndsProgress() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = BatchLibrary()
    let saver = MediaSaver(downloader: BatchFiles(), library: library, directory: root)
    let share = MediaShareModel()
    let captured = owner
    let operations = MediaOperations(owner: captured)
    share.prepare(media("a"), owner: captured, saver: saver) {
      !operations.isInvalidated && operations.owner == captured
    }
    operations.invalidate()
    while share.preparing { await Task.yield() }
    #expect(share.file == nil && share.failure == nil)
    #expect(await library.saved == 0)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  func idleBatchesReleaseOnDismissAndRetainedBatchesAreBoundedWithoutEvictingRunningWork()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = BatchFiles()
    let library = BatchLibrary()
    let saver = MediaSaver(downloader: files, library: library, directory: root)
    let operations = MediaOperations(owner: owner, maximumRetainedBatches: 2)

    let untouched = operations.batch(
      owner: owner, post: PostIdentity(postID: "p-idle"), media: [media("a")])
    #expect(operations.retainedBatchCount == 1)
    operations.releaseIfIdle(untouched)
    #expect(operations.retainedBatchCount == 0)

    let running = operations.batch(
      owner: owner, post: PostIdentity(postID: "p-running"), media: [media("d")])
    running.save([.remote("d")], using: saver)
    while await files.counts["d"] == nil { await Task.yield() }

    let saved = operations.batch(
      owner: owner, post: PostIdentity(postID: "p-saved"), media: [media("a")])
    saved.save([.remote("a")], using: saver)
    await idle(saved)
    // Completed batch has activity so dismissing its gallery keeps its saved state.
    operations.releaseIfIdle(saved)
    #expect(operations.retainedBatchCount == 2)

    // Adding a third batch evicts the completed LRU entry instead of the running one.
    let newest = operations.batch(
      owner: owner, post: PostIdentity(postID: "p-new"), media: [media("c")])
    #expect(operations.retainedBatchCount == 2)
    #expect(
      operations.batch(owner: owner, post: PostIdentity(postID: "p-running"), media: [media("d")])
        === running)
    #expect(
      operations.batch(owner: owner, post: PostIdentity(postID: "p-new"), media: [media("c")])
        === newest)

    running.cancel()
    await files.release()
    await idle(running)
  }
}
