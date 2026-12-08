import Foundation
import RoostAppleBridges
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostProtocol
import RoostTestSupport
import Testing

@testable import RoostUI

@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct PostAppearanceExecutionTests {
  @Test(arguments: [false, true], ["ordinary", "history-repost"])
  func historicalQuoteRemainsReadableButItsParentSnapshotCannotExportAssets(
    _ first: Bool, _ kind: String
  )
    async throws
  {
    let s = try await AppearanceTestSystem.make(entrance: "history")
    defer { s.base.base.close() }
    let rows = try await s.load(kind: kind, first: first)
    #expect(rows.count == 2)
    let owner = s.base.owner
    let validator = MediaAccessValidator(
      store: s.store, settings: { _ in nil }, validateOwner: { _ in })
    for row in rows {
      #expect(row.available)
      if kind == "ordinary" { #expect(row.quote?.available == true) }
      let snapshot = PostImageSnapshot(row)
      let loader = AppearanceImageLoader()
      var rejected = false
      do {
        _ = try await PostImageAssetPreparer.prepare(
          snapshot, loader: loader,
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          limits: PostImageExportLimits(),
          validateSources: {
            for source in snapshot.sources {
              try await validator.imageSource(
                source.post, owner: owner, includesMedia: source.includesMedia)
            }
          })
      } catch { rejected = true }
      let historical = row.appearance?.post.postID == "199"
      #expect(rejected == historical)
      #expect(await loader.count == (historical ? 0 : 1))
    }
  }
  @Test(
    arguments: ["home", "list", "search", "detail", "bookmark-server", "bookmark-local"],
    [false, true])
  func downloadFlagsDoNotBlockVisibleAppearancesInEitherReadOrder(
    _ entrance: String, _ first: Bool
  ) async throws {
    let s = try await AppearanceTestSystem.make(entrance: entrance)
    defer { s.base.base.close() }
    let owner = s.base.owner
    let validator = MediaAccessValidator(
      store: s.store, settings: { _ in nil }, validateOwner: { _ in })
    for kind in ["download-denied", "download-partial"] {
      let rows = try await s.load(kind: kind, first: first)
      for row in rows {
        let media = try #require(row.media.first)
        let appearance = try #require(row.appearance)
        #expect(media.kind == .video)
        #expect(row.mediaAccess().canDownload(media))
        try await validator.download(media, appearance: appearance, owner: owner)
      }
    }
  }
  @Test(arguments: ["home", "list", "search", "detail", "notification"], [false, true])
  func partialReadsCannotClearKnownRestrictionsOnARepostEvent(_ entrance: String, _ first: Bool)
    async throws
  {
    for kind in ["limited", "warning", "sensitive"] {
      let s = try await AppearanceTestSystem.make(entrance: entrance)
      defer { s.base.base.close() }
      _ = try await s.loadRows(kind: kind, first: first)
      _ = try await s.loadRows(kind: "partial", first: first)
      let owner = s.base.owner
      let validator = MediaAccessValidator(
        store: s.store, settings: { _ in nil }, validateOwner: { _ in })
      let access = try await validator.access(
        post: PostIdentity(postID: "SYNTHETIC-event"), owner: owner)
      #expect(!access.isAllowed && !access.canExport)
      let original = try await validator.access(
        post: PostIdentity(postID: "SYNTHETIC-original"), owner: owner)
      #expect(original.isAllowed && original.canExport)
    }
  }
  @Test(
    arguments: ["home", "list", "search", "detail", "bookmark-server", "bookmark-local"],
    [false, true])
  func galleryObserverAndSaveBoundaryRetainTheirAppearanceAfterRestrictionsArrive(
    _ entrance: String, _ first: Bool
  ) async throws {
    for kind in ["limited", "warning", "sensitive"] {
      let s = try await AppearanceTestSystem.make(entrance: entrance)
      defer { s.base.base.close() }
      let before = try await s.load(kind: "ordinary", first: first)
      let row = try #require(before.first)
      let appearance = try #require(row.appearance)
      #expect(appearance.post == PostIdentity(postID: "SYNTHETIC-event"))
      #expect(appearance.original == PostIdentity(postID: "SYNTHETIC-original"))
      #expect(appearance.occurrence?.entry.query == s.query)
      let owner = s.base.owner
      let validator = MediaAccessValidator(
        store: s.store, settings: { _ in nil },
        validateOwner: {
          guard $0 == owner else { throw OwnershipError.superseded }
        })
      let model = MediaSurfaceModel()
      let watching = Task {
        await model.watch(appearance: appearance, owner: owner, validator: validator)
      }
      try await waitForObservation { model.access?.isAllowed == true }
      _ = try await s.load(kind: kind, first: first)
      try await waitForObservation { model.access?.isAllowed == false }
      let files = PermissionFiles()
      let photos = PermissionPhotos()
      let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: directory) }
      let saver = MediaSaver(
        downloader: files, library: photos, directory: directory,
        validateAppearance: { try await validator.download($0, appearance: $1, owner: $2) },
        checkAppearancePermission: {
          try await validator.resolveDownloadPermission($0, appearance: $1, owner: $2)
        })
      let media = try #require(row.media.first)
      await #expect(throws: (any Error).self) {
        try await saver.save(media, owner: owner, post: row.id, appearance: appearance)
      }
      await #expect(throws: (any Error).self) {
        try await saver.prepare(media, owner: owner, post: row.id, appearance: appearance)
      }
      #expect(await files.calls == 0)
      #expect(await photos.saved == 0)
      let safe = try await validator.access(
        post: PostIdentity(postID: "SYNTHETIC-original"), owner: owner)
      #expect(safe.isAllowed && safe.canExport)
      model.stop()
      watching.cancel()
      await watching.value
    }
  }

  /// The system player's full screen covers the gallery, which cancels and restarts its watch.
  /// The restarted watch keeps the last answer instead of reading as "not viewable" (which
  /// closed the video under the full screen), and still follows later restrictions.
  @Test func watchingTheSamePostAgainKeepsItsAccessAndStillFollowsRestrictions() async throws {
    let s = try await AppearanceTestSystem.make(entrance: "home")
    defer { s.base.base.close() }
    let row = try #require(try await s.load(kind: "ordinary", first: true).first)
    let appearance = try #require(row.appearance)
    let owner = s.base.owner
    let validator = MediaAccessValidator(
      store: s.store, settings: { _ in nil },
      validateOwner: {
        guard $0 == owner else { throw OwnershipError.superseded }
      })
    let model = MediaSurfaceModel()
    let first = Task {
      await model.watch(appearance: appearance, owner: owner, validator: validator)
    }
    try await waitForObservation { model.access?.isAllowed == true }
    first.cancel()
    await first.value
    let second = Task {
      await model.watch(appearance: appearance, owner: owner, validator: validator)
    }
    await Task.yield()
    #expect(model.access?.isAllowed == true)
    _ = try await s.load(kind: "sensitive", first: true)
    try await waitForObservation { model.access?.isAllowed == false }
    model.stop()
    #expect(model.access == nil)
    second.cancel()
    await second.value
  }

  @Test(arguments: [false, true], ["limited", "warning", "sensitive"])
  func notificationAppearanceRevokesExportWhenItsTargetEventBecomesRestricted(
    _ first: Bool, _ kind: String
  )
    async throws
  {
    let s = try await AppearanceTestSystem.make(entrance: "notification")
    defer { s.base.base.close() }
    let rows = try await s.loadRows(kind: "ordinary", first: first)
    let notes = rows.flatMap(\.children).compactMap {
      if case .notification(let note) = $0.content { note } else { nil }
    }
    let appearance = try #require(notes.first?.contextAppearance)
    #expect(appearance.context == .notification)
    let owner = s.base.owner
    let validator = MediaAccessValidator(
      store: s.store, settings: { _ in nil }, validateOwner: { _ in })
    try await validator.imageSource(appearance, owner: owner, includesMedia: true)
    _ = try await s.loadRows(kind: kind, first: first)
    await #expect(throws: (any Error).self) {
      try await validator.imageSource(appearance, owner: owner, includesMedia: true)
    }
    let independent = try #require(notes.last?.contextAppearance)
    try await validator.imageSource(independent, owner: owner, includesMedia: true)
  }
}
