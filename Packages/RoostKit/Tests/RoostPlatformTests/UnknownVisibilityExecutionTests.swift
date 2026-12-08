import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostProtocol
import Testing

@testable import RoostUI

@MainActor @Suite(.serialized) struct UnknownVisibilityExecutionTests {
  @Test(arguments: ["home", "search", "detail"], [false, true])
  func unknownVisibilityKeepsReadingButRejectsExecutionWithoutFreshEvidence(
    _ entrance: String, _ repost: Bool
  ) async throws {
    let s = try await AppearanceTestSystem.make(entrance: entrance)
    defer { s.base.base.close() }
    let row = try await s.loadUnknownVisibility(repost: repost)
    #expect(row.available && row.text != nil && row.media.count == 1)
    let owner = s.base.owner
    let validator = MediaAccessValidator(
      store: s.store, settings: { _ in nil },
      validateOwner: { guard $0 == owner else { throw OwnershipError.superseded } })
    // Reading remains available, including a gallery. It is never execution permission.
    let reading = try await validator.observe(row.appearance!, owner: owner)
    var iterator = reading.makeAsyncIterator()
    #expect(await iterator.next()?.available == true)
    var downloaded = false
    do {
      try await validator.download(row.media[0], appearance: row.appearance, owner: owner)
      downloaded = true
    } catch {}
    #expect(!downloaded)
    let snapshot = PostImageSnapshot(row)
    let loader = AppearanceImageLoader()
    var prepared = false
    do {
      _ = try await PostImageAssetPreparer.prepare(
        snapshot, loader: loader,
        environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
        limits: PostImageExportLimits(),
        validateSources: {
          for source in snapshot.sources {
            try await validator.imageSource(
              source.post, owner: owner, includesMedia: source.includesMedia)
          }
        })
      prepared = true
    } catch {}
    #expect(!prepared)
    #expect(await loader.count == 0)
  }
}

extension AppearanceTestSystem {
  func loadUnknownVisibility(repost: Bool) async throws -> PostRowModel {
    let original = ProfileTimelineWire.tweet(
      "SYNTHETIC-original", author: "SYNTHETIC-author", media: true)
    if repost {
      try await loadVisibilityPage(
        ProfileTimelineWire.tweet(
          "SYNTHETIC-event", author: "SYNTHETIC-actor", original: original, partial: true))
    } else {
      try await loadVisibilityPage(
        ProfileTimelineWire.tweet(
          "SYNTHETIC-original", author: "SYNTHETIC-author", media: true, partial: true))
      var second = try #require(original.objectValue)
      second["core"] = nil
      var legacy = try #require(second["legacy"]?.objectValue)
      legacy["user_id_str"] = nil
      second["legacy"] = .object(legacy)
      try await loadVisibilityPage(.object(second))
    }
    let snapshot = try await store.snapshot(binding)
    let root = PostIdentity(postID: repost ? "SYNTHETIC-event" : "SYNTHETIC-original")
    #expect(snapshot.posts[root]?.viewer.visibility == nil)
    let rows = try await TimelineProjector().project(snapshot)
    return try #require(
      rows.flatMap(\.children).compactMap {
        if case .post(let row) = $0.content { row } else { nil }
      }.first)
  }
  func loadVisibilityPage(_ tweet: JSONValue) async throws {
    var page = try #require(
      ProfileTimelineWire.page([ProfileTimelineWire.entry("SYNTHETIC-entry", tweet: tweet)])
        .at(["user", "result", "timeline", "timeline"]))
    for key in profile.normalization.timelinePath.reversed() { page = .object([key: page]) }
    await transport.replace([page])
    let ticket = try await store.begin(.refresh, binding: binding)
    let delivery = try await source.fetch(ticket)
    try await source.validate(delivery.lease)
    try await store.commit(delivery.batch, ticket: ticket, lease: delivery.lease)
    await source.release(delivery.lease)
  }
}
