import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostProtocol
import RoostText
import RoostUI
import Synchronization
import Testing

@MainActor @Suite(.serialized) struct ProfileRepostTimelineTests {
  nonisolated static var placements: [(String, String, String)] {
    ["single", "module", "quote", "media"].flatMap { position in
      ["same-author-repeated", "two-reposters", "original-and-repost"].flatMap { identity in
        ["complete", "partial", "restricted-first", "restricted-last"].map {
          (position, identity, $0)
        }
      }
    }
  }
  @Test(arguments: placements)
  func repostIdentityAndRestrictionsSurviveEachPlacementAndBothConflictOrders(
    _ placement: (String, String, String)
  ) async throws {
    let (position, identity, shape) = placement
    let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-viewer"), sessionGeneration: 1)
    let query = QueryIdentity(
      account: owner.id, timeline: .user, owner: "SYNTHETIC-subject", child: "reposts")
    let quoted = ProfileTimelineWire.tweet("SYNTHETIC-quote", author: "SYNTHETIC-quoter")
    let full = ProfileTimelineWire.tweet(
      "SYNTHETIC-original", author: "SYNTHETIC-creator", quote: position == "quote" ? quoted : nil,
      media: position == "media")
    var bodies = [
      full,
      shape == "partial"
        ? ProfileTimelineWire.tweet(
          "SYNTHETIC-original", author: "SYNTHETIC-creator", partial: true) : full,
    ]
    if shape == "restricted-first" { bodies[0] = ProfileTimelineWire.restricted(full) }
    if shape == "restricted-last" { bodies[1] = ProfileTimelineWire.restricted(full) }
    let values = bodies.enumerated().map { index, body in
      identity == "original-and-repost" && index == 0
        ? body
        : ProfileTimelineWire.tweet(
          "SYNTHETIC-event-\(index)",
          author: identity == "two-reposters" ? "SYNTHETIC-actor-\(index)" : "SYNTHETIC-actor",
          original: body)
    }
    let entries: [JSONValue]
    if position == "module" {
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
    let profile = try NormalizationProfile(
      name: "SYNTHETIC-reposts", version: 1,
      timelinePath: ["user", "result", "timeline", "timeline"], indexUnit: .unicodeScalar)
    let batch = try await TimelineNormalizer.normalize(
      ProfileTimelineWire.page(entries), profile: profile,
      context: NormalizationContext(
        query: query, direction: .refresh, responseRevision: "SYNTHETIC"))
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    try await store.commit(
      batch, ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
    let snapshot = try await store.snapshot(binding)
    let rows = try await TimelineProjector().project(snapshot)
    let posts = rows.flatMap(\.children).compactMap { child -> PostRowModel? in
      if case .post(let value) = child.content { value } else { nil }
    }
    #expect(posts.count == 2)
    #expect(posts.allSatisfy { $0.id == PostIdentity(postID: "SYNTHETIC-original") })
    #expect(Set(snapshot.state.entries.flatMap(\.occurrences)).count >= 2)
    #expect(posts.filter(\.isRepost).count == (identity == "original-and-repost" ? 1 : 2))
    #expect(
      posts.filter(\.isRepost).allSatisfy {
        $0.repostedByUser != nil && $0.repostedBy?.hasPrefix("@") == true
      })
    if shape.hasPrefix("restricted") {
      #expect(posts.allSatisfy { !$0.available && !$0.mediaAccess().isAllowed })
    } else {
      #expect(posts.allSatisfy { $0.available && $0.text != nil })
    }
    #expect(snapshot.posts.keys.filter { $0.postID == "SYNTHETIC-original" }.count == 1)
  }
  @Test(arguments: [
    "next", "terminal", "missing-cursor", "empty-with-next", "cursor-only", "same-cursor",
    "two-cycle", "duplicate-page",
  ])
  func liveRepostsPaginationUsesOpaqueCursorsAndStopsWithoutDroppingSharedBodies(_ boundary: String)
    async throws
  {
    let s = try await ProfileServiceTestSystem.make()
    defer { s.base.close() }
    let tweet = ProfileTimelineWire.tweet(
      "SYNTHETIC-event", author: "SYNTHETIC-actor",
      original: ProfileTimelineWire.tweet("SYNTHETIC-original", author: "SYNTHETIC-creator"))
    let entry = ProfileTimelineWire.entry("SYNTHETIC-entry", tweet: tweet)
    let firstRows = ["empty-with-next", "cursor-only"].contains(boundary) ? [] : [entry]
    let first = ProfileTimelineWire.page(
      firstRows
        + (boundary == "missing-cursor" ? [] : [ProfileTimelineWire.cursor("SYNTHETIC-A/+==")]),
      terminal: boundary == "terminal")
    let second = ProfileTimelineWire.page(
      (boundary == "duplicate-page" ? [entry] : [])
        + (boundary == "same-cursor"
          ? [ProfileTimelineWire.cursor("SYNTHETIC-A/+==")]
          : boundary == "two-cycle" ? [ProfileTimelineWire.cursor("SYNTHETIC-B/+==")] : []),
      terminal: !["same-cursor", "two-cycle"].contains(boundary))
    let third = ProfileTimelineWire.page([ProfileTimelineWire.cursor("SYNTHETIC-A/+==")])
    let transport = ProfileTimelineTransport([first, second, third])
    let material = PostActionTestMaterial(.none)
    material.ready.withLock { $0 = true }
    let context = LiveRequestContext(
      service: s.base.accounts,
      pipeline: RequestPipeline(
        transport: transport, scheduler: try RequestScheduler(maximumRequests: 100)),
      webClient: material,
      transactions: BrowserMaterialCache(generator: PostActionTestTransactions(fault: .none)))
    let source = LiveTimelineDataSource(context: context, catalog: ReviewedTimelineCatalog())
    let store = TimelineStore(observations: context.observations)
    let query = QueryIdentity(
      account: s.owner.id, timeline: .user, owner: "SYNTHETIC-subject", child: "reposts")
    let binding = try await store.bind(slotID: UUID(), query: query, account: s.owner)
    for direction in [LoadDirection.refresh, .append, .append] {
      do {
        let ticket = try await store.begin(direction, binding: binding)
        let delivery = try await source.fetch(ticket)
        try await source.validate(delivery.lease)
        try await store.commit(delivery.batch, ticket: ticket, lease: delivery.lease)
        await source.release(delivery.lease)
      } catch { break }
    }
    let snapshot = try await store.snapshot(binding)
    let rows = try await TimelineProjector().project(snapshot).filter { !$0.pinned }
    #expect(rows.count == firstRows.count)
    let requests = await transport.requests
    let postRequests = requests.filter { $0.url?.lastPathComponent == "UserRepostsTimeline" }
    #expect(
      postRequests.count
        <= (boundary == "two-cycle"
          ? 3 : ["terminal", "missing-cursor"].contains(boundary) ? 1 : 2))
    #expect(requests.allSatisfy { $0.httpMethod == "GET" })
    #expect(snapshot.state.loads[.append] == .exhausted || snapshot.state.cursors[.bottom] == nil)
  }
}
