import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostProtocol
import RoostUI
import Synchronization
import Testing

@MainActor @Suite(.serialized) struct ProfileDirectoryShapeTests {
  @Test(
    arguments: ["verified", "known"],
    ["nonempty", "empty", "duplicate", "unavailable", "missing", "null", "wrong-type"])
  func eachNativeDirectoryDistinguishesSevenResponseShapesAndIgnoresTranslatedBio(
    _ directory: String, _ shape: String
  ) async throws {
    let s = try await ProfileServiceTestSystem.make()
    defer { s.base.close() }
    var person = try #require(ProfileTimelineWire.user("SYNTHETIC-person").objectValue)
    person["profile_bio"] = .object(["description": .string("SYNTHETIC source bio")])
    person["grok_translated_bio"] = .object(["text": .string("SYNTHETIC translated bio")])
    if shape == "unavailable" {
      person = ["__typename": .string("UserUnavailable"), "rest_id": .string("SYNTHETIC-person")]
    }
    let entry: JSONValue = .object([
      "entryId": .string("SYNTHETIC-person-entry"), "sortIndex": .string("1"),
      "content": .object([
        "entryType": .string("TimelineTimelineItem"),
        "itemContent": .object([
          "itemType": .string("TimelineUser"), "user_results": .object(["result": .object(person)]),
        ]),
      ]),
    ])
    let entries = shape == "empty" ? [] : shape == "duplicate" ? [entry, entry] : [entry]
    let body =
      shape == "missing"
      ? JSONValue.object([:])
      : shape == "null"
        ? .object(["user": .null])
        : shape == "wrong-type"
          ? .object(["user": .string("SYNTHETIC")])
          : ProfileTimelineWire.page(entries, terminal: true)
    let transport = ProfileTimelineTransport([body])
    let material = PostActionTestMaterial(.none)
    material.ready.withLock { $0 = true }
    let context = LiveRequestContext(
      service: s.base.accounts,
      pipeline: RequestPipeline(transport: transport, scheduler: try RequestScheduler()),
      webClient: material,
      transactions: BrowserMaterialCache(generator: PostActionTestTransactions(fault: .none)))
    let source = LiveTimelineDataSource(context: context, catalog: ReviewedTimelineCatalog())
    let store = TimelineStore(observations: context.observations)
    let query = QueryIdentity(
      account: s.owner.id, timeline: .userDirectory, owner: s.target.userID, child: directory)
    let binding = try await store.bind(slotID: UUID(), query: query, account: s.owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    if ["missing", "null", "wrong-type"].contains(shape) {
      await #expect(throws: (any Error).self) { try await source.fetch(ticket) }
      #expect(try await store.snapshot(binding).users.isEmpty)
      return
    }
    let delivery = try await source.fetch(ticket)
    try await source.validate(delivery.lease)
    try await store.commit(delivery.batch, ticket: ticket, lease: delivery.lease)
    await source.release(delivery.lease)
    let snapshot = try await store.snapshot(binding)
    #expect(snapshot.users.count == (shape == "empty" ? 0 : 1))
    #expect(snapshot.state.loads[.append] == .exhausted)
    if shape == "nonempty" || shape == "duplicate" {
      #expect(
        snapshot.users[UserIdentity(userID: "SYNTHETIC-person")]?.bio == "SYNTHETIC source bio")
    }
    #expect(await transport.requests.count == 1)
  }
  @Test(arguments: [
    "nonempty", "empty", "duplicate", "unavailable", "missing", "null", "wrong-type",
  ])
  func contextParserCoversTheSameSevenShapesWithoutFabricatingAUserOrCount(_ shape: String) throws {
    let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-owner"), sessionGeneration: 1)
    let target = UserIdentity(userID: "SYNTHETIC-target")
    let full: JSONValue = .object([
      "id_str": .string("SYNTHETIC-person"), "name": .string("SYNTHETIC Person"),
      "screen_name": .string("synthetic"),
    ])
    let partial: JSONValue = .object(["id_str": .string("SYNTHETIC-person")])
    var body: [String: JSONValue] = [:]
    if shape == "null" {
      body["users"] = .null
    } else if shape == "wrong-type" {
      body["users"] = .string("SYNTHETIC")
    } else if shape != "missing" {
      body["users"] = .array(
        shape == "empty"
          ? []
          : shape == "duplicate" ? [partial, full] : shape == "unavailable" ? [partial] : [full])
    }
    if ["missing", "null", "wrong-type"].contains(shape) {
      #expect(throws: (any Error).self) {
        try FollowingContextPage.decode(.object(body), owner: owner, target: target)
      }
    } else {
      let page = try FollowingContextPage.decode(.object(body), owner: owner, target: target)
      #expect(page.users.count == (shape == "empty" ? 0 : 1))
      #expect(page.totalCount == nil)
      if shape == "duplicate" {
        #expect(
          FollowingContextSummary(page: page, owner: owner, target: target).names == ["@synthetic"])
      }
    }
  }
}
