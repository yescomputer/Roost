import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostProtocol
import Synchronization
import Testing

@testable import RoostUI

private let discoveryAppearanceCases: [((String, String), (String, Bool))] = {
  let surfaces = ["explore", "segment", "story-top"]
  let chains = ["direct", "quote", "retweet", "nested-module"]
  let kinds = ["hidden", "warning", "limited", "partial-unknown"]
  var cases: [((String, String), (String, Bool))] = []
  for (chain, name) in chains.enumerated() {
    for restriction in 0..<(kinds.count * 2) {
      let surface = surfaces[(chain + restriction) % surfaces.count]
      cases.append(((surface, name), (kinds[restriction / 2], restriction % 2 == 1)))
    }
  }
  return cases
}()

@MainActor @Suite(.serialized, .timeLimit(.minutes(4))) struct ExploreAppearanceTests {
  @Test(arguments: ["explore", "segment"], [false, true])
  func emptyAndOpaqueSectionsDoNotInventPostsOrLoseTheirReadResult(_ surface: String, _ frame: Bool)
    async throws
  {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    // provenance: synthetic; the frame deliberately contains no readable native content.
    let entries: [JSONValue] =
      frame
      ? [
        .object([
          "entryId": .string("SYNTHETIC-frame"), "sortIndex": .string("1"),
          "content": .object([
            "entryType": .string("TimelineTimelineItem"),
            "itemContent": .object([
              "itemType": .string("TimelineFrame"),
              "payload": .string("SYNTHETIC opaque"),
            ]),
          ]),
        ])
      ] : []
    let snapshot = try await s.readSurface(surface, entries: entries)
    #expect(snapshot.state.lastRead != nil)
    #expect(snapshot.state.entries.count == (frame ? 1 : 0))
    #expect(snapshot.posts.isEmpty)
    #expect(try await TimelineProjector().project(snapshot).isEmpty)
  }

  /// Every chain meets every restriction order; the surfaces rotate so that each one still
  /// meets every chain and every restriction order.
  @Test(arguments: discoveryAppearanceCases)
  func discoveryAppearancesKeepRestrictionUnionAndCentralMediaAccess(
    _ entrance: (String, String), _ restriction: (String, Bool)
  ) async throws {
    let (surface, chain) = entrance
    let (kind, reversed) = restriction
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let plain = ProfileTimelineWire.tweet("SYNTHETIC-post", author: "SYNTHETIC-author", media: true)
    let restricted: JSONValue
    if kind == "hidden" {
      restricted = .object([
        "__typename": .string("TweetUnavailable"), "rest_id": .string("SYNTHETIC-post"),
        "message": .string("SYNTHETIC unavailable"),
      ])
    } else if kind == "warning" {
      restricted = AppearanceTestSystem.warning(plain)
    } else {
      restricted = ProfileTimelineWire.restricted(plain)
    }
    let other =
      kind == "partial-unknown"
      ? ProfileTimelineWire.tweet("SYNTHETIC-post", author: "SYNTHETIC-author", partial: true)
      : plain
    let raw = reversed ? [other, restricted] : [restricted, other]
    let values = raw.enumerated().map { index, item -> JSONValue in
      switch chain {
      case "quote":
        return ProfileTimelineWire.tweet(
          "SYNTHETIC-parent-\(index)", author: "SYNTHETIC-parent-author", quote: item)
      case "retweet":
        return ProfileTimelineWire.tweet(
          "SYNTHETIC-repost-\(index)", author: "SYNTHETIC-reposter", original: item)
      default: return item
      }
    }
    var entries = values.enumerated().map {
      ProfileTimelineWire.entry(String(100 - $0.offset), tweet: $0.element)
    }
    if chain == "nested-module" {
      entries = [
        .object([
          "entryId": .string("SYNTHETIC-module"), "sortIndex": .string("100"),
          "content": .object([
            "entryType": .string("TimelineTimelineModule"),
            "items": .array(
              entries.enumerated().map { index, entry in
                .object([
                  "entryId": .string("SYNTHETIC-child-\(index)"),
                  "item": .object(["itemContent": entry.at(["content", "itemContent"])!]),
                ])
              }),
          ]),
        ])
      ]
    }
    let snapshot = try await s.readSurface(surface, entries: entries)
    let rows = try await TimelineProjector().project(snapshot).flatMap(\.children).compactMap {
      if case .post(let post) = $0.content { post } else { nil }
    }
    #expect(rows.count == 2)
    for row in rows {
      let affected =
        chain == "quote" ? try #require(row.quote).interactionPost(owner: s.base.owner) : row
      if kind == "warning" {
        #expect(affected.available && affected.mediaAccess().isMasked)
        #expect(!affected.mediaAccess().canExport && affected.mediaAccess(revealed: true).isAllowed)
      } else {
        #expect(!affected.available && !affected.mediaAccess(revealed: true).isAllowed)
        #expect(affected.text == nil && !affected.mediaAccess().canExport)
      }
    }
  }
  @Test(
    arguments: ["explore", "segment", "story-top"],
    [(1, 1), (10, 10), (100, 100), (1000, 300)])
  func fourDiscoveryScalesMeasureActualLinearProjectionVisits(
    _ surface: String, _ scale: (Int, Int)
  ) async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let (input, expectedWindow) = scale
    let post = ProfileTimelineWire.tweet(
      "SYNTHETIC-repeated", author: "SYNTHETIC-author", media: true)
    let snapshot = try await s.readSurface(
      surface,
      entries: (0..<input).map {
        ProfileTimelineWire.entry(String(10000 - $0), tweet: post)
      })
    let counts = Mutex<[TimelineProjectionWork.Step: Int]>([:])
    let rows = try await TimelineProjectionWork.$record.withValue(
      { step in counts.withLock { $0[step, default: 0] += 1 } },
      operation: { try await TimelineProjector().project(snapshot) })
    let measured = counts.withLock { $0 }
    #expect(rows.count == expectedWindow)
    #expect(snapshot.posts.count <= 2)
    #expect(measured[.indexedEntry] == expectedWindow)
    #expect(measured[.projectedEntry] == expectedWindow)
    #expect((measured[.lookup] ?? 0) <= 8 * expectedWindow)
    #expect((measured[.indexedChild] ?? 0) == 0)
  }
}
