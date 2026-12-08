import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPlatform
import RoostProtocol
import Synchronization
import Testing

@testable import RoostUI

@MainActor @Suite(.serialized) struct RepostVisibilityTests {
  nonisolated static var placements: [(String, Bool, Bool)] {
    ["home", "following", "list", "search", "profile", "reposts", "bookmarks"].flatMap { entrance in
      [false, true].flatMap { restrictedFirst in
        [false, true].map { (entrance, restrictedFirst, $0) }
      }
    }
  }
  @Test(arguments: placements)
  func outerRepostRestrictionsHideOnlyTheirOccurrencesAcrossReadingEntrances(
    _ placement: (String, Bool, Bool)
  ) async throws {
    let (entrance, restrictedFirst, module) = placement
    let s = try await ProfileServiceTestSystem.make()
    defer { s.base.close() }
    let kind: TimelineKind =
      switch entrance {
      case "home", "following": .home
      case "list": .list
      case "search": .search
      case "bookmarks": .bookmarks
      default: .userPosts
      }
    let query = QueryIdentity(
      account: s.owner.id, timeline: kind,
      owner: kind == .bookmarks || kind == .home || kind == .search ? nil : "SYNTHETIC-subject",
      child: entrance == "reposts" ? "reposts" : nil,
      sort: entrance == "home" ? "ranked" : "latest",
      filter: entrance == "search" ? "SYNTHETIC" : "")
    let browser = try #require(s.base.accounts.browserProfile(for: s.owner))
    let catalog = ReviewedTimelineCatalog()
    let profile = try #require(catalog.profile(for: query, browser: browser))
    let original = ProfileTimelineWire.tweet(
      "SYNTHETIC-original", author: "SYNTHETIC-creator",
      quote: ProfileTimelineWire.tweet("SYNTHETIC-quote", author: "SYNTHETIC-quoter"), media: true)
    let outer = ProfileTimelineWire.tweet(
      "SYNTHETIC-event", author: "SYNTHETIC-actor", original: original)
    let restricted = ProfileTimelineWire.restricted(outer)
    let ordinary = ProfileTimelineWire.tweet(
      "SYNTHETIC-ordinary-event", author: "SYNTHETIC-other-actor", original: original)
    let values =
      (restrictedFirst ? [restricted, outer] : [outer, restricted]) + [ordinary, original]
    let entries: [JSONValue]
    if module {
      entries = [
        .object([
          "entryId": .string("SYNTHETIC-module"), "sortIndex": .string("1"),
          "content": .object([
            "entryType": .string("TimelineTimelineModule"),
            "items": .array(
              values.enumerated().map {
                .object([
                  "entryId": .string("SYNTHETIC-child-\($0.offset)"),
                  "item": .object(["itemContent": ProfileTimelineWire.item($0.element)]),
                ])
              }),
          ]),
        ])
      ]
    } else {
      entries = values.enumerated().map {
        ProfileTimelineWire.entry("SYNTHETIC-entry-\($0.offset)", tweet: $0.element)
      }
    }
    var page = try #require(
      ProfileTimelineWire.page(entries).at(["user", "result", "timeline", "timeline"]))
    for component in profile.normalization.timelinePath.reversed() {
      page = .object([component: page])
    }
    var pages = [page]
    if entrance == "list" {
      let headerQuery = QueryIdentity(
        account: s.owner.id, timeline: .listHeader, owner: query.owner)
      let header = try #require(catalog.profile(for: headerQuery, browser: browser))
      var list: JSONValue = .object([
        "id_str": .string("SYNTHETIC-subject"), "name": .string("SYNTHETIC list"),
        "mode": .string("private"), "member_count": .integer(0),
        "user": .object(["id_str": .string(s.owner.id.userID)]),
      ])
      for component in header.normalization.timelinePath.reversed() {
        list = .object([component: list])
      }
      pages.insert(list, at: 0)
    }
    let transport = ProfileTimelineTransport(pages)
    let material = PostActionTestMaterial(.none)
    material.ready.withLock { $0 = true }
    let context = LiveRequestContext(
      service: s.base.accounts,
      pipeline: RequestPipeline(
        transport: transport, scheduler: try RequestScheduler(maximumRequests: 100)),
      webClient: material,
      transactions: BrowserMaterialCache(generator: PostActionTestTransactions(fault: .none)))
    let source = LiveTimelineDataSource(context: context, catalog: catalog)
    let store = TimelineStore(observations: context.observations)
    let binding = try await store.bind(slotID: UUID(), query: query, account: s.owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    let delivery = try await source.fetch(ticket)
    try await source.validate(delivery.lease)
    try await store.commit(delivery.batch, ticket: ticket, lease: delivery.lease)
    await source.release(delivery.lease)
    let snapshot = try await store.snapshot(binding)
    #expect(snapshot.posts[PostIdentity(postID: "SYNTHETIC-event")]?.viewer.visibility != .visible)
    #expect(
      snapshot.posts[PostIdentity(postID: "SYNTHETIC-original")]?.viewer.visibility == .visible)
    let rows = try await TimelineProjector().project(snapshot).flatMap(\.children).compactMap {
      if case .post(let post) = $0.content { post } else { nil }
    }
    #expect(rows.count == 4)
    for row in rows {
      #expect(row.id == PostIdentity(postID: "SYNTHETIC-original"))
      let isRestricted = row.repostedByUser == UserIdentity(userID: "SYNTHETIC-actor")
      #expect(row.available == !isRestricted)
      #expect(row.mediaAccess(revealed: true).isAllowed == !isRestricted)
      let exported = PostImageSnapshot(row)
      #expect(exported.post.available == !isRestricted)
      if isRestricted {
        #expect(
          row.text == nil && row.media.isEmpty && row.quote == nil && row.article == nil
            && row.card == nil)
        #expect(exported.post.text == nil && exported.post.media.isEmpty && exported.quote == nil)
      } else {
        #expect(row.text != nil && row.media.count == 1 && row.quote?.available == true)
      }
    }
  }
}
