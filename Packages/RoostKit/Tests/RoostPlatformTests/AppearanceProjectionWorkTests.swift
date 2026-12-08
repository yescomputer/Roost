import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostProtocol
import Testing

@testable import RoostUI

/// The companion coverage assertion counts production loop executions, rather than wall
/// time or a copy of the lookup algorithm. This input also runs unchanged on the old code.
@MainActor @Suite(.serialized) struct AppearanceProjectionWorkTests {
  @Test(arguments: ["plain", "quotes", "module"])
  func threeHundredPlacementsUseTheSameProjectionPath(_ shape: String) async throws {
    let s = try await AppearanceTestSystem.make(entrance: "home")
    defer { s.base.base.close() }
    var entries = (0..<300).map { index in
      let post = ProfileTimelineWire.tweet(
        "SYNTHETIC-post-\(index)", author: "SYNTHETIC-author", media: true)
      let root =
        shape == "quotes"
        ? ProfileTimelineWire.tweet(
          "SYNTHETIC-parent-\(index)", author: "SYNTHETIC-author", quote: post) : post
      return ProfileTimelineWire.entry("\(100000-index)", tweet: root)
    }
    if shape == "module" {
      entries = [
        .object([
          "entryId": .string("SYNTHETIC-module"), "sortIndex": .string("1"),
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
    var page = try #require(
      ProfileTimelineWire.page(entries).at(["user", "result", "timeline", "timeline"]))
    for key in s.profile.normalization.timelinePath.reversed() { page = .object([key: page]) }
    await s.transport.replace([page])
    let ticket = try await s.store.begin(.refresh, binding: s.binding)
    let delivery = try await s.source.fetch(ticket)
    try await s.source.validate(delivery.lease)
    try await s.store.commit(delivery.batch, ticket: ticket, lease: delivery.lease)
    await s.source.release(delivery.lease)
    let rows = try await TimelineProjector().project(s.store.snapshot(s.binding))
    let posts = rows.flatMap(\.children).compactMap {
      if case .post(let post) = $0.content { post } else { nil }
    }
    #expect(posts.count == 300)
    #expect(
      posts.allSatisfy {
        $0.available && $0.text != nil && $0.media.count == (shape == "quotes" ? 0 : 1)
      })
    if shape == "quotes" {
      #expect(posts.allSatisfy { $0.quote?.available == true && $0.quote?.text != nil })
    }
  }
}
