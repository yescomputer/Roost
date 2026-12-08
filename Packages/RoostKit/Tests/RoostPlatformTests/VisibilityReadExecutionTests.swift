import Foundation
import RoostAppleBridges
import RoostApplication
import RoostCredentials
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import SwiftUI
import Testing

@testable import RoostUI

@MainActor @Suite(.serialized) struct VisibilityReadExecutionTests {
  @Test(
    arguments: ["download", "file", "batch", "image"],
    ["visible", "restricted", "unknown", "failure", "wrong-post", "quoted-only"])
  func unknownExecutionUsesOneFreshIdentityMatchedReadBeforeResources(
    _ route: String, _ answer: String
  ) async throws {
    let s = try await VisibilityReadTestSystem.make()
    defer { s.base.close() }
    let row = try await s.row()
    #expect(row.available && row.text != nil)
    let before = await s.transport.requests.count
    await s.transport.enqueue([VisibilityReadTestSystem.answer(answer)])
    await s.transport.fail(answer == "failure")
    let files = VisibilityFiles()
    let photos = PermissionPhotos()
    let validator = s.validator
    let saver = MediaSaver(
      downloader: files, library: photos, directory: s.base.root.appendingPathComponent("saves"),
      validateAppearance: { try await validator.download($0, appearance: $1, owner: $2) },
      checkAppearancePermission: {
        try await validator.resolveDownloadPermission($0, appearance: $1, owner: $2)
      })
    let loader = AppearanceImageLoader()
    let snapshot = PostImageSnapshot(row)
    var allowed = false
    var failure: MediaSaveFailure?
    do {
      if route == "image" {
        _ = try await PostImageAssetPreparer.prepare(
          snapshot, loader: loader,
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          limits: PostImageExportLimits(),
          validateSources: {
            for source in snapshot.sources {
              try await validator.imageSource(
                source.post, owner: s.base.owner, includesMedia: source.includesMedia)
            }
          })
      } else if route == "file" {
        let file = try await saver.prepare(
          row.media[0], owner: s.base.owner, appearance: row.appearance)
        file.close()
      } else if route == "batch" {
        let batch = MediaSaveBatch(
          owner: s.base.owner, media: row.media, appearance: row.appearance)
        batch.save(row.media.map(\.id), using: saver)
        try await waitForObservation { !batch.running }
        if case .failed(let error) = batch.states[row.media[0].id] { throw error }
        #expect(batch.savedCount == 1)
      } else {
        _ = try await saver.save(row.media[0], owner: s.base.owner, appearance: row.appearance)
      }
      allowed = true
    } catch { failure = error as? MediaSaveFailure }
    #expect(allowed == (answer == "visible"))
    if route != "image", answer != "visible" {
      #expect(
        failure
          == (answer == "restricted"
            ? .contentRestricted
            : answer == "unknown"
              ? .visibilityUnknown : .visibilityReadFailed))
    }
    #expect(await s.transport.requests.count - before == 1)
    #expect(await s.transport.maximumInFlight == 1)
    #expect(await files.calls == (answer == "visible" && route != "image" ? 1 : 0))
    #expect(await loader.count == (answer == "visible" && route == "image" ? 1 : 0))
    #expect(
      await photos.saved == (answer == "visible" && ["download", "batch"].contains(route) ? 1 : 0))
    let stored = try await s.store.mediaProjection(s.post, owner: s.base.owner)
    #expect(
      stored?.post.author != nil && stored?.post.content != nil && stored?.post.media?.count == 1)
    #expect(await s.transport.requests.allSatisfy { $0.httpMethod == "GET" })
  }

  @Test(arguments: [false, true])
  func completeObjectsAndCompletedVisibilityDoNotCauseRepeatedReads(_ initiallyKnown: Bool)
    async throws
  {
    let s = try await VisibilityReadTestSystem.make(known: initiallyKnown)
    defer { s.base.close() }
    let row = try await s.row()
    let before = await s.transport.requests.count
    if !initiallyKnown { await s.transport.enqueue([VisibilityReadTestSystem.complete()]) }
    for _ in 0..<3 {
      try await s.validator.download(row.media[0], appearance: row.appearance, owner: s.base.owner)
      try await s.validator.imageSource(row.appearance!, owner: s.base.owner, includesMedia: true)
    }
    #expect(await s.transport.requests.count - before == (initiallyKnown ? 0 : 1))
    #expect(
      try await s.store.mediaProjection(s.post, owner: s.base.owner)?.viewer.visibility == .visible)
  }

  @Test(arguments: ["unknown", "failure"])
  func rejectedVisibilityCanBeExplicitlyRetried(_ answer: String) async throws {
    let s = try await VisibilityReadTestSystem.make()
    defer { s.base.close() }
    let row = try await s.row()
    let before = await s.transport.requests.count
    await s.transport.enqueue([VisibilityReadTestSystem.answer(answer)])
    await s.transport.fail(answer == "failure")
    await #expect(throws: PostVisibilityReadError.self) {
      try await s.validator.download(row.media[0], appearance: row.appearance, owner: s.base.owner)
    }
    #expect(await s.transport.requests.count - before == 1)
    await s.transport.enqueue([VisibilityReadTestSystem.complete()])
    await s.transport.fail(false)
    try await s.validator.download(row.media[0], appearance: row.appearance, owner: s.base.owner)
    #expect(await s.transport.requests.count - before == 2)
  }

  @Test func partialRepostReadsTheEventRatherThanBorrowingItsVisibleOriginal() async throws {
    let s = try await VisibilityReadTestSystem.make(repost: true)
    defer { s.base.close() }
    let row = try await s.row()
    let before = await s.transport.requests.count
    await s.transport.enqueue([VisibilityReadTestSystem.answer("visible", repost: true)])
    try await s.validator.download(row.media[0], appearance: row.appearance, owner: s.base.owner)
    let requests = await s.transport.requests
    #expect(requests.count - before == 1)
    let variables = try #require(
      URLComponents(url: requests.last!.url!, resolvingAgainstBaseURL: false)?
        .queryItems?.first { $0.name == "variables" }?.value)
    #expect(
      try JSONValue.parse(Data(variables.utf8)).at(["focalTweetId"])?.stringValue
        == "SYNTHETIC-event")
  }

  @Test func aConcurrentCookieRotationDoesNotSupersedeAVisibilityRead() async throws {
    let s = try await VisibilityReadTestSystem.make()
    defer { s.base.close() }
    let row = try await s.row()
    await s.transport.enqueue([VisibilityReadTestSystem.complete()])
    let entered = TestEvents<Void>()
    let gate = TestSuspension()
    await s.transport.onRead { _ in
      entered.send(())
      try await gate.wait()
    }
    let task = Task {
      try await s.validator.imageSource(row.appearance!, owner: s.base.owner, includesMedia: true)
    }
    _ = try await entered.next()
    let competing = try await s.base.accounts.beginRequest(owner: s.base.owner)
    try await s.base.accounts.commitCookies(
      [CookieRecord(name: "ct0", value: "SYNTHETIC newer", domain: ".x.com")],
      from: #require(URL(string: "https://x.com/home")), request: competing)
    await s.base.accounts.finishRequest(competing)
    gate.release()
    _ = try await task.value
  }

  @Test(arguments: ["cancel", "session"])
  func staleOrCancelledVisibilityReadCannotCommitOrRequestAssets(_ change: String) async throws {
    let s = try await VisibilityReadTestSystem.make()
    defer { s.base.close() }
    let row = try await s.row()
    await s.transport.enqueue([VisibilityReadTestSystem.complete()])
    let entered = TestEvents<Void>()
    let gate = TestSuspension()
    await s.transport.onRead { _ in
      entered.send(())
      try await gate.wait()
    }
    let task = Task {
      try await s.validator.imageSource(row.appearance!, owner: s.base.owner, includesMedia: true)
    }
    _ = try await entered.next()
    if change == "cancel" {
      task.cancel()
    } else {
      _ = try await s.base.loginAgain()
    }
    gate.release()
    await #expect(throws: (any Error).self) { try await task.value }
    if change != "session" {
      #expect(
        try await s.store.mediaProjection(s.post, owner: s.base.owner)?.viewer.visibility == nil)
    }
  }

  @Test func imageSourcesCheckUnknownPostsSeriallyBeforeAnyAssets() async throws {
    let s = try await VisibilityReadTestSystem.make()
    defer { s.base.close() }
    let partial = ProfileTimelineWire.tweet(
      s.post.postID, author: "SYNTHETIC-author", media: true, partial: true)
    let parent = ProfileTimelineWire.tweet(
      "SYNTHETIC-parent", author: "SYNTHETIC-author", quote: partial, media: true, partial: true)
    var second = try #require(
      ProfileTimelineWire.tweet(
        "SYNTHETIC-parent", author: "SYNTHETIC-author", quote: partial, media: true
      ).objectValue)
    second["core"] = nil
    var legacy = try #require(second["legacy"]?.objectValue)
    legacy["user_id_str"] = nil
    second["legacy"] = .object(legacy)
    let binding = try await s.reader.open(
      slotID: UUID(),
      query: QueryIdentity(
        account: s.base.owner.id, timeline: .post, owner: "SYNTHETIC-parent"), account: s.base.owner
    )
    await s.transport.enqueue([parent, .object(second)])
    _ = try await s.reader.load(.refresh, binding: binding)
    _ = try await s.reader.load(.refresh, binding: binding)
    let rows = try await TimelineProjector().project(s.reader.snapshot(binding))
    let row = try #require(
      rows.flatMap(\.children).compactMap {
        if case .post(let row) = $0.content { row } else { nil }
      }.first)
    let snapshot = PostImageSnapshot(row)
    #expect(snapshot.sources.count == 2)
    let before = await s.transport.requests.count
    await s.transport.enqueue([
      ProfileTimelineWire.tweet(
        "SYNTHETIC-parent", author: "SYNTHETIC-author", quote: partial, media: true),
      VisibilityReadTestSystem.complete(),
    ])
    let entered = TestEvents<Int>()
    let gates = [TestSuspension(), TestSuspension()]
    await s.transport.onRead { count in
      let index = count - before - 1
      entered.send(index)
      try await gates[index].wait()
    }
    let loader = AppearanceImageLoader()
    let task = Task {
      try await PostImageAssetPreparer.prepare(
        snapshot, loader: loader,
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
        limits: PostImageExportLimits(),
        validateSources: {
          for source in snapshot.sources {
            try await s.validator.imageSource(
              source.post, owner: s.base.owner, includesMedia: source.includesMedia)
          }
        })
    }
    for index in gates.indices {
      #expect(try await entered.next() == index)
      #expect(await s.transport.requests.count - before == index + 1)
      #expect(await s.transport.maximumInFlight == 1)
      #expect(await loader.count == 0)
      gates[index].release()
    }
    _ = try await task.value
    #expect(await loader.count == 2)
  }

  @Test func visibilityReadDoesNotJoinAnAlreadyFlyingDetail() async throws {
    let s = try await VisibilityReadTestSystem.make()
    defer { s.base.close() }
    let row = try await s.row()
    let before = await s.transport.requests.count
    let entered = TestEvents<Void>()
    let gate = TestSuspension()
    await s.transport.enqueue([
      VisibilityReadTestSystem.answer("unknown"), VisibilityReadTestSystem.complete(),
    ])
    await s.transport.onRead { count in
      if count == before + 1 {
        entered.send(())
        try await gate.wait()
      }
    }
    let old = Task { try await s.reader.load(.refresh, binding: s.binding) }
    _ = try await entered.next()
    try await s.validator.download(row.media[0], appearance: row.appearance, owner: s.base.owner)
    #expect(await s.transport.requests.count - before == 2)
    gate.release()
    _ = try await old.value
    #expect(
      try await s.store.mediaProjection(s.post, owner: s.base.owner)?.viewer.visibility == .visible)
  }

  @Test(arguments: ["unknown", "failure", "restricted"])
  func sharingExplainsVisibilityFailureAndOffersAnExplicitNewAttempt(_ answer: String) async throws
  {
    let s = try await VisibilityReadTestSystem.make()
    defer { s.base.close() }
    let snapshot = PostImageSnapshot(try await s.row())
    let loader = AppearanceImageLoader()
    let validator = s.validator
    let validate: @Sendable () async throws -> Void = {
      for source in snapshot.sources {
        try await validator.imageSource(
          source.post, owner: s.base.owner, includesMedia: source.includesMedia)
      }
    }
    let model = PostImageExportModel()
    await s.transport.enqueue([VisibilityReadTestSystem.answer(answer)])
    await s.transport.fail(answer == "failure")
    model.generate(
      snapshot, images: loader,
      environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
      colorScheme: .light, dynamicType: .large, locale: Locale(identifier: "en"),
      layoutDirection: .leftToRight, validateSources: validate)
    try await waitForObservation { !model.preparing }
    #expect(model.artifact == nil)
    #expect(
      model.failure
        == (answer == "unknown"
          ? .visibilityUnknown
          : answer == "restricted"
            ? .visibilityRestricted : .visibilityReadFailed))
    #expect(await loader.count == 0)
    if answer != "restricted" {
      await s.transport.enqueue([VisibilityReadTestSystem.complete()])
      await s.transport.fail(false)
      model.generate(
        snapshot, images: loader,
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
        colorScheme: .light, dynamicType: .large, locale: Locale(identifier: "en"),
        layoutDirection: .leftToRight, validateSources: validate)
      try await waitForObservation { !model.preparing }
      #expect(model.failure == nil && model.artifact != nil)
    }
  }
}
