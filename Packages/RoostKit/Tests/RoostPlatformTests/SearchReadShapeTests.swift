import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPlatform
import RoostProtocol
import RoostUI
import Synchronization
import Testing

actor SearchShapeTransport: HTTPTransport {
  var body: JSONValue
  var byOperation: [String: JSONValue] = [:]
  var failing: String?
  var cancelled = false
  var requests: [URLRequest] = []
  var statusByOperation: [String: Int] = [:]
  init(_ body: JSONValue) { self.body = body }
  func replace(_ body: JSONValue, operation: String? = nil) {
    if let operation { byOperation[operation] = body } else { self.body = body }
  }
  func fail(_ operation: String?, cancelled: Bool = false) {
    failing = operation
    self.cancelled = cancelled
  }
  func status(_ code: Int, operation: String) { statusByOperation[operation] = code }
  func send(_ request: URLRequest, maximumBytes: Int) throws -> NetworkResponse {
    requests.append(request)
    let operation = request.url?.lastPathComponent ?? ""
    if operation == failing {
      if cancelled { throw CancellationError() }
      throw URLError(.notConnectedToInternet)
    }
    return NetworkResponse(
      url: try #require(request.url), status: statusByOperation[operation] ?? 200,
      body: try JSONEncoder().encode(byOperation[operation] ?? body))
  }
}

@MainActor @Suite(.serialized) struct SearchReadShapeTests {
  enum Route: CaseIterable, Sendable {
    case lists, languages, safety, mentions, bookmarks, muting, banner
  }
  enum Shape: CaseIterable, Sendable {
    case valid, empty, missing, null, wrongType, duplicate, businessError, partial
  }
  @Test(arguments: Route.allCases, Shape.allCases)
  func eachReadUsesItsRealServiceAndRejectsAnErrorAsEmptySuccess(_ route: Route, _ shape: Shape)
    async throws
  {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let wire = Self.wire(route, shape, owner: s.base.owner)
    let transport = SearchShapeTransport(wire)
    let material = PostActionTestMaterial(.none)
    material.ready.withLock { $0 = true }
    let context = LiveRequestContext(
      service: s.base.accounts,
      pipeline: RequestPipeline(
        transport: transport, scheduler: try RequestScheduler(maximumRequests: 100)),
      webClient: material,
      transactions: BrowserMaterialCache(generator: PostActionTestTransactions(fault: .none)))
    let scalar = [Route.safety, .muting, .banner].contains(route)
    let accepted =
      [.valid, .partial, .duplicate, .empty].contains(shape)
      && !(scalar && [Shape.duplicate, .empty].contains(shape))
      && !(route == .safety && shape == .partial)
    func execute() async throws {
      switch route {
      case .safety:
        let value = try await LiveSearchSafety(context: context).read(
          owner: s.base.owner, fresh: true)
        #expect(value.observation?.owner == s.base.owner)
      case .languages:
        let values = try await LiveSearchLanguages(context: context).languages(owner: s.base.owner)
        if shape == .partial { #expect(values.count == 1 && !values[0].selectable) }
        if shape == .duplicate { #expect(values.count == 1) }
      case .muting, .banner:
        let result = try await LiveListAppearance(context: context).read(
          "SYNTHETIC-list", owner: s.base.owner, fresh: true)
        if shape == .partial { #expect(result.value.muting == nil && result.value.banner == nil) }
      default:
        let query = QueryIdentity(
          account: s.base.owner.id,
          timeline: route == .lists ? .search : route == .mentions ? .notifications : .bookmarks,
          child: route == .lists ? "list" : route == .mentions ? "mentions" : "search",
          filter: route == .mentions ? "" : "SYNTHETIC")
        let store = TimelineStore(observations: context.observations)
        let binding = try await store.bind(slotID: UUID(), query: query, account: s.base.owner)
        let ticket = try await store.begin(.refresh, binding: binding)
        let source = LiveTimelineDataSource(context: context, catalog: ReviewedTimelineCatalog())
        let delivery = try await source.fetch(ticket)
        try await source.validate(delivery.lease)
        try await store.commit(delivery.batch, ticket: ticket, lease: delivery.lease)
        await source.release(delivery.lease)
        _ = try await TimelineProjector().project(store.snapshot(binding))
      }
    }
    if accepted {
      try await execute()
    } else {
      do {
        try await execute()
        Issue.record("Malformed response became a successful empty result")
      } catch {
        if shape == .businessError { #expect(RequestOutcome.describe(error).codes == [186]) }
      }
    }
    #expect(await transport.requests.count == 1)
  }
  static func wire(_ route: Route, _ shape: Shape, owner: AccountRef) -> JSONValue {
    var payload: JSONValue
    var path: [String] = []
    if route == .safety {
      var values: [String: JSONValue] = [
        "optInBlocking": .bool(true), "optInFiltering": .bool(false),
      ]
      if shape == .partial { values["optInFiltering"] = nil }
      payload = .object(values)
    } else if route == .languages {
      let language: JSONValue = .object([
        "code": .string("en"), "name": .string("SYNTHETIC English"),
        "local_name": .string("SYNTHETIC English"), "status": .string("production"),
      ])
      payload = .array(
        shape == .duplicate
          ? [language, language]
          : shape == .empty
            ? [] : shape == .partial ? [.object(["code": .string("en")])] : [language])
      path = ["supported_languages", "supported_languages"]
    } else if route == .muting || route == .banner {
      var list = SearchListReadTransport.list(owner: owner).objectValue!
      if shape == .partial {
        list["muting"] = nil
        list["default_banner_media"] = nil
      }
      payload = .object(list)
      path = ["list"]
    } else {
      let content: JSONValue
      if route == .lists {
        content = .object([
          "itemType": .string("TimelineTwitterList"),
          "list": SearchListReadTransport.list(owner: owner),
        ])
      } else if route == .mentions {
        content = .object([
          "itemType": .string("TimelineNotification"), "id": .string("SYNTHETIC-note"),
          "rich_message": .object(["text": .string("SYNTHETIC notice")]),
        ])
      } else {
        content = ProfileTimelineWire.item(
          ProfileTimelineWire.tweet("SYNTHETIC-post", author: "SYNTHETIC-author"))
      }
      let entry: JSONValue = .object([
        "entryId": .string("SYNTHETIC-entry"), "sortIndex": .string("9"),
        "content": .object(["entryType": .string("TimelineTimelineItem"), "itemContent": content]),
      ])
      var entries = shape == .empty ? [] : shape == .duplicate ? [entry, entry] : [entry]
      if shape == .partial {
        entries.append(
          .object([
            "entryId": .string("SYNTHETIC-bad"), "sortIndex": .string("1"),
            "content": .object(["entryType": .string("SYNTHETIC-future")]),
          ]))
      }
      payload = .object([
        "instructions": .array([
          .object(["type": .string("TimelineAddEntries"), "entries": .array(entries)])
        ])
      ])
      path =
        route == .lists
        ? ["search_by_raw_query", "search_timeline", "timeline"]
        : route == .mentions
          ? ["viewer_v2", "user_results", "result", "notification_timeline", "timeline"]
          : ["search_by_raw_query", "bookmarks_search_timeline", "timeline"]
    }
    switch shape {
    case .missing: return route == .safety ? .object([:]) : .object(["data": .object([:])])
    case .null: payload = .null
    case .wrongType: payload = .string("SYNTHETIC wrong type")
    case .empty where route != .languages && ![Route.lists, .mentions, .bookmarks].contains(route):
      payload = .object([:])
    case .duplicate where [Route.safety, .muting, .banner].contains(route):
      payload = .array([payload, payload])
    default: break
    }
    for key in path.reversed() { payload = .object([key: payload]) }
    var root: [String: JSONValue] =
      route == .safety ? payload.objectValue ?? [:] : ["data": payload]
    if route == .safety && [Shape.null, .wrongType, .duplicate].contains(shape) { return payload }
    if shape == .businessError { root["errors"] = .array([.object(["code": .integer(186)])]) }
    return .object(root)
  }
}
