import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import RoostText
import Synchronization
import Testing

/// Synthetic HTTP boundary; the service, signing, request ownership, scheduler, decoders and
/// observation clock are production objects. Faults are injected only at external boundaries.
actor ExploreTestTransport: HTTPTransport, DebugTransportDispatchReporting {
  var settings = ExploreTestTransport.original
  static var original: JSONValue {
    .object([
      "is_stories_available": .bool(false), "is_unified_trends": .bool(true), "places": .array([]),
      "use_current_location": .bool(true), "use_fun_mode_stories": .bool(false),
      "use_personalized_trends": .bool(true),
    ])
  }
  var wrongRead: JSONValue?
  func setWrongRead(_ value: JSONValue) { wrongRead = value }
  var fault = "success"
  var baseline = 0
  var writes = 0
  var requests: [URLRequest] = []
  var readStatus = 200
  var completion = "success"
  func setCompletion(_ value: String) {
    completion = value
    readStatus = value == "401" ? 401 : 200
  }
  var ordinal = 0
  var events: [String] = []
  var hold: String?
  let entered = TestEvents<Void>()
  let completed = TestEvents<Int>()
  let release = TestSuspension()
  var after: @Sendable (Bool) async throws -> Void = { _ in }
  var names: [String: String] = [:]
  var placeRows: [String: JSONValue] = [:]
  var routes: [String: JSONValue] = [:]
  func route(_ name: String, to value: JSONValue) { routes[name] = value }
  var timelineRoutes: [String: JSONValue] = [:]
  func routeTimeline(_ id: String, to value: JSONValue) { timelineRoutes[id] = value }
  var readPayload: JSONValue?
  func configure(_ fault: String, after: @escaping @Sendable (Bool) async throws -> Void = { _ in })
  {
    self.fault = fault
    baseline = writes
    self.after = after
  }
  func replace(_ value: JSONValue) {
    settings = value
    for row in value.at(["places"])?.arrayValue ?? [] {
      if let id = row.at(["place_id"])?.stringValue, let name = row.at(["name"])?.stringValue {
        names[id] = name
        placeRows[id] = row
      }
    }
  }
  func fixture(_ value: JSONValue?) { readPayload = value }
  func arm(_ operation: String) { hold = operation }
  func fields(_ request: URLRequest) -> [String: String] {
    let query =
      URLComponents(
        string: "https://example.invalid/?"
          + String(data: request.httpBody ?? Data(), encoding: .utf8)!.replacingOccurrences(
            of: "+", with: "%20"))?.queryItems ?? []
    return Dictionary(query.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, new in new })
  }
  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    let url = try #require(request.url)
    let write = request.httpMethod == "POST"
    let completion = completion
    requests.append(request)
    ordinal += 1
    let requestOrdinal = ordinal
    defer { completed.send(requestOrdinal) }
    events.append("\(ordinal):\(write ? "POST" : "GET"):start")
    DebugTransportDispatch.onTransportDispatch?()
    if write { writes += 1 }
    if fault == "transport-after-handoff", write { throw URLError(.notConnectedToInternet) }
    let form = fields(request)
    let feedback = url.path.contains("insert_feedback/")
    var status = write ? 200 : readStatus
    var body = Data()
    if write {
      if !["refused-200", "refused-4xx"].contains(fault), !feedback,
        !url.path.contains("/friendships/"),
        var values = settings.objectValue
      {
        for (key, value) in form {
          if key == "places" {
            values[key] = .array(
              value == "0"
                ? []
                : value.split(separator: ",").map {
                  placeRows[String($0)]
                    ?? .object([
                      "place_id": .string(String($0)),
                      "name": .string(names[String($0)] ?? "SYNTHETIC localized place"),
                    ])
                })
          } else {
            values[key] = .bool(value == "true")
          }
        }
        settings = .object(values)
      }
      switch fault {
      case "timeout-after": throw URLError(.timedOut)
      case "disconnect-after": throw URLError(.networkConnectionLost)
      case "cancel-after": throw CancellationError()
      case "refused-200", "refused-4xx":
        status = fault == "refused-4xx" ? 403 : 200
        body = Data(#"{"errors":[{"code":186,"message":"SYNTHETIC refusal"}]}"#.utf8)
      case "malformed-write-response", "ack-missing": body = Data("{}".utf8)
      default: body = feedback ? Data("true".utf8) : Data()
      }
      if fault == "success", let value = routes[url.lastPathComponent] {
        body = try JSONEncoder().encode(value)
      }
    } else {
      if fault == "preflight-failed" { throw URLError(.notConnectedToInternet) }
      if writes > baseline, fault == "ack-read-failed" { throw URLError(.networkConnectionLost) }
      var value = settings
      if url.path.contains("explore_locations") {
        value = .array([
          .object([
            "place_id": .string("SYNTHETIC-place/+= &字"), "name": .string("SYNTHETIC Maple"),
            "location_type": .string("Country"),
          ])
        ])
      } else if url.lastPathComponent == "GenericTimelineById",
        let variables = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
          .first(where: { $0.name == "variables" })?.value,
        let id = try JSONValue.parse(Data(variables.utf8)).at(["timelineId"])?.stringValue,
        let routed = timelineRoutes[id]
      {
        value = routed
      } else if let routed = routes[url.lastPathComponent] {
        value = routed
      } else if let readPayload {
        value = readPayload
      }
      if writes > baseline, fault == "ack-mismatch" { value = wrongRead ?? Self.original }
      if writes > baseline, fault == "missing-read" { value = .object([:]) }
      body = try JSONEncoder().encode(value)
    }
    try await after(write)
    if hold == (write ? "POST" : url.lastPathComponent) {
      hold = nil
      entered.send(())
      try await release.wait()
    }
    if completion == "failure" { throw URLError(.networkConnectionLost) }
    if completion == "cancel" { throw CancellationError() }
    ordinal += 1
    events.append("\(ordinal):\(write ? "POST" : "GET"):complete")
    return NetworkResponse(url: url, status: status, body: body)
  }
}

final class ExploreTestTransactions: TransactionIDGenerating, Sendable {
  let fault = Mutex("success")
  func material(for owner: AccountRef, profile: BrowserProfile) -> String { "SYNTHETIC" }
  func transactionID(method: String, path: String, material: String) throws -> String {
    if method == "POST", fault.withLock({ $0 }) == "prepare-throttle" {
      throw SchedulingError.localThrottle(retryAfter: .seconds(30))
    }
    if method == "POST", fault.withLock({ $0 }) == "prepare-failed" {
      throw URLError(.notConnectedToInternet)
    }
    return "SYNTHETIC-TRANSACTION"
  }
}

@MainActor struct ExploreTestSystem {
  let base: UnsentTestSystem
  let transport: ExploreTestTransport
  let pipeline: RequestPipeline
  let transactions: ExploreTestTransactions
  let context: LiveRequestContext
  let settings: LiveExploreSettings
  let store: TimelineStore
  static func make(_ fault: String = "success") async throws -> Self {
    let base = try await UnsentTestSystem.make()
    let transport = ExploreTestTransport()
    await transport.configure(fault)
    let materialFault: PostActionFault = fault == "material-failed" ? .materialOffline : .none
    let material = PostActionTestMaterial(materialFault)
    material.ready.withLock { $0 = true }
    let transactions = ExploreTestTransactions()
    transactions.fault.withLock { $0 = fault }
    let pipeline = try RequestPipeline(
      transport: transport, scheduler: RequestScheduler(maximumRequests: 200, maximumPerOrigin: 30))
    let context = LiveRequestContext(
      service: base.accounts, pipeline: pipeline, webClient: material,
      transactions: BrowserMaterialCache(generator: transactions))
    let store = TimelineStore(observations: context.observations)
    return Self(
      base: base, transport: transport, pipeline: pipeline, transactions: transactions,
      context: context,
      settings: LiveExploreSettings(context: context), store: store)
  }
  func configure(_ fault: String) async {
    transactions.fault.withLock { $0 = fault }
    await transport.configure(fault)
  }
  func seedTrend(_ kind: TrendFeedbackKind = .notInterested, binding old: TimelineBinding? = nil)
    async throws -> FeedbackPosition
  {
    let query = QueryIdentity(account: base.owner.id, timeline: .explore)
    let binding: TimelineBinding
    if let old {
      binding = old
    } else {
      binding = try await store.bind(slotID: UUID(), query: query, account: base.owner)
    }
    let ticket = try await store.begin(.refresh, binding: binding)
    let info: JSONValue = .object([
      "feedbackKeys": .array([.string("SYNTHETIC-key")]),
      "feedbackMetadata": .string("SYNTHETIC metadata +/= 字"),
    ])
    let actions: JSONValue = .array([
      .object([
        "key": .string("SYNTHETIC-key"),
        "value": .object([
          "feedbackType": .string("SeeFewer"),
          "feedbackUrl": .string("/2/guide/insert_feedback/" + kind.rawValue + ".json"),
          "prompt": .string("SYNTHETIC prompt"), "confirmation": .string("SYNTHETIC confirmation"),
          "hasUndoAction": .bool(false),
        ]),
      ])
    ])
    let trend = try ExploreTrend.decode(
      .object([
        "name": .string("SYNTHETIC trend"),
        "trend_url": .object(["url": .string("twitter://trending/SYNTHETIC-story")]),
      ]), info: info, actions: actions)
    let entries = ["before", "target", "after"].enumerated().map { index, id in
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: id), sortIndex: String(10 - index),
        content: .item(id == "target" ? .trend(trend) : .label("SYNTHETIC " + id)))
    }
    try await store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(query: query, direction: .refresh, instructions: [.add(entries)]),
        issues: []), ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: base.owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
    return FeedbackPosition(binding: binding, generation: ticket.generation, entryID: "target")
  }
}

extension ExploreTestSystem {
  nonisolated static func overview(_ timeline: JSONValue) -> JSONValue {
    func segment(_ id: String, initial: Bool) -> JSONValue {
      var value: [String: JSONValue] = ["id": .string("SYNTHETIC-" + id)]
      if initial { value["timeline"] = timeline }
      return .object([
        "id": .string(id), "labelText": .string("SYNTHETIC " + id), "timeline": .object(value),
      ])
    }
    let first = segment("for_you", initial: true)
    return .object([
      "data": .object([
        "explore_page": .object([
          "body": .object([
            "__typename": .string("SegmentedTimelines"), "initialTimeline": first,
            "timelines": .array([first, segment("trending", initial: false)]),
          ])
        ])
      ])
    ])
  }
  nonisolated static var story: JSONValue {
    .object([
      "data": .object([
        "ai_trend_by_rest_id": .object([
          "result": .object([
            "rest_id": .string("SYNTHETIC-story"),
            "page": .object([
              "post_timelines": .array(
                ["top", "latest"].map { label in
                  .object([
                    "label": .string(label),
                    "post_timeline": .object(["id": .string("SYNTHETIC-" + label)]),
                  ])
                })
            ]),
          ])
        ])
      ])
    ])
  }
  nonisolated static func timeline(_ entries: [JSONValue], terminal: Bool = false) -> JSONValue {
    var instructions: [JSONValue] = [
      .object(["type": .string("TimelineAddEntries"), "entries": .array(entries)])
    ]
    if terminal {
      instructions.append(
        .object(["type": .string("TimelineTerminateTimeline"), "direction": .string("Bottom")]))
    }
    return .object(["instructions": .array(instructions)])
  }
  func readSurface(
    _ surface: String, entries: [JSONValue], terminal: Bool = false,
    feedbackActions: JSONValue? = nil
  ) async throws
    -> TimelineSnapshot
  {
    var timeline = Self.timeline(entries, terminal: terminal)
    if let feedbackActions, var fields = timeline.objectValue {
      fields["responseObjects"] = .object(["feedbackActions": feedbackActions])
      timeline = .object(fields)
    }
    await transport.route("ExplorePage", to: Self.overview(timeline))
    await transport.route("AiTrendByRestId", to: Self.story)
    await transport.route(
      "GenericTimelineById",
      to: .object(["data": .object(["timeline": .object(["timeline": timeline])])]))
    await transport.route(
      "ConnectTabTimeline",
      to: .object(["data": .object(["connect_tab_timeline": .object(["timeline": timeline])])]))
    let query = query(surface)
    let binding = try await store.bind(slotID: UUID(), query: query, account: base.owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    let source = LiveTimelineDataSource(context: context, catalog: ReviewedTimelineCatalog())
    let delivery = try await source.fetch(ticket)
    do {
      try await source.validate(delivery.lease)
      try await store.commit(delivery.batch, ticket: ticket, lease: delivery.lease)
    } catch {
      await source.release(delivery.lease)
      throw error
    }
    await source.release(delivery.lease)
    return try await store.snapshot(binding)
  }
  func query(_ surface: String) -> QueryIdentity {
    switch surface {
    case "segment":
      QueryIdentity(
        account: base.owner.id, timeline: .exploreSegment, owner: "trending",
        child: "SYNTHETIC-trending")
    case "story-top", "story-latest":
      QueryIdentity(
        account: base.owner.id, timeline: .newsStory, owner: "SYNTHETIC-story",
        child: surface == "story-top" ? "SYNTHETIC-top" : "SYNTHETIC-latest")
    case "connect": QueryIdentity(account: base.owner.id, timeline: .connectPeople)
    default: QueryIdentity(account: base.owner.id, timeline: .explore)
    }
  }
}
