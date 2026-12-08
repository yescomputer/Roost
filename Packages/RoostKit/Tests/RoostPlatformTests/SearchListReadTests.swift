import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import Synchronization
import Testing

actor SearchListReadTransport: HTTPTransport {
  let owner: AccountRef
  var requests: [URLRequest] = []
  var safety: JSONValue = .object(["optInBlocking": .bool(true), "optInFiltering": .bool(false)])
  var directoryPages = 0
  var cycle = false
  var bannerError: Int?
  var afterRead: @Sendable () async throws -> Void = {}
  init(owner: AccountRef) { self.owner = owner }
  func configure(
    safety: JSONValue? = nil, cycle: Bool = false, bannerError: Int? = nil,
    afterRead: @escaping @Sendable () async throws -> Void = {}
  ) {
    if let safety { self.safety = safety }
    self.cycle = cycle
    self.bannerError = bannerError
    self.afterRead = afterRead
  }
  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    requests.append(request)
    let url = try #require(request.url)
    #expect(request.httpMethod == nil || request.httpMethod == "GET")
    let value: JSONValue
    if url.lastPathComponent == "searchSafetyReadonly" {
      value = safety
    } else if url.lastPathComponent == "ListsManagementPageTimeline" {
      directoryPages += 1
      var instructions: [JSONValue] = []
      if directoryPages == 1 {
        instructions.append(
          .object([
            "type": .string("TimelineAddEntries"),
            "entries": .array([
              .object([
                "entryId": .string("SYNTHETIC-list-entry"), "sortIndex": .string("2"),
                "content": .object([
                  "entryType": .string("TimelineTimelineItem"),
                  "itemContent": .object([
                    "itemType": .string("TimelineTwitterList"), "list": Self.list(owner: owner),
                  ]),
                ]),
              ])
            ]),
          ]))
      }
      if cycle || directoryPages == 1 {
        instructions.append(
          .object([
            "type": .string("TimelineAddEntries"),
            "entries": .array([
              .object([
                "entryId": .string("cursor-bottom"), "sortIndex": .string("1"),
                "content": .object([
                  "entryType": .string("TimelineTimelineCursor"), "cursorType": .string("Bottom"),
                  "value": .string("SYNTHETIC-next"),
                ]),
              ])
            ]),
          ]))
      } else {
        instructions.append(
          .object(["type": .string("TimelineTerminateTimeline"), "direction": .string("Bottom")]))
      }
      var root: [String: JSONValue] = [
        "data": .object([
          "viewer": .object([
            "list_management_timeline": .object([
              "timeline": .object(["instructions": .array(instructions)])
            ])
          ])
        ])
      ]
      if let bannerError {
        root["errors"] = .array([
          .object([
            "code": .integer(Int64(bannerError)),
            "path": .array(
              [
                "viewer", "list_management_timeline", "timeline", "instructions", "entries",
                "content", "items", "item", "itemContent", "list", "default_banner_media_results",
                "result",
              ].map(JSONValue.string)),
          ])
        ])
      }
      value = .object(root)
    } else if url.lastPathComponent == "ListByRestId" {
      value = .object(["data": .object(["list": Self.list(owner: owner)])])
    } else {
      throw URLError(.badURL)
    }
    try await afterRead()
    return NetworkResponse(url: url, status: 200, body: try JSONEncoder().encode(value))
  }
  static func list(owner: AccountRef) -> JSONValue {
    .object([
      "id_str": .string("SYNTHETIC-list"), "name": .string("SYNTHETIC List"),
      "mode": .string("Private"), "member_count": .integer(0), "muting": .bool(false),
      "user_results": .object(["result": .object(["rest_id": .string(owner.id.userID)])]),
      "default_banner_media": .object([
        "media_info": .object([
          "original_img_url": .string("https://pbs.twimg.com/media/SYNTHETIC.png")
        ])
      ]),
    ])
  }
}

@MainActor struct SearchListReadTests {
  func system() async throws -> (UnsentTestSystem, SearchListReadTransport, LiveRequestContext) {
    let base = try await UnsentTestSystem.make()
    let transport = SearchListReadTransport(owner: base.owner)
    let material = PostActionTestMaterial(.none)
    material.ready.withLock { $0 = true }
    let context = LiveRequestContext(
      service: base.accounts,
      pipeline: RequestPipeline(
        transport: transport,
        scheduler: try RequestScheduler(maximumRequests: 100, maximumPerOrigin: 20)),
      webClient: material,
      transactions: BrowserMaterialCache(generator: PostActionTestTransactions(fault: .none)))
    return (base, transport, context)
  }
  @Test func safetyReadUsesCurrentViewerAndRealExecutionGate() async throws {
    let (base, transport, context) = try await system()
    let read = try await LiveSearchSafety(context: context).read(owner: base.owner, fresh: true)
    #expect(read.value == SearchSafety(optInBlocking: true, optInFiltering: false))
    #expect(read.observation?.owner == base.owner)
    let requests = await transport.requests
    try #require(requests.count == 1)
    #expect(requests[0].url?.pathComponents[7] == base.owner.id.userID)
  }
  @Test func incompleteSafetyNeverBecomesFalseDefaults() async throws {
    let (base, transport, context) = try await system()
    await transport.configure(safety: .object(["optInFiltering": .bool(false)]))
    await #expect(throws: (any Error).self) {
      try await LiveSearchSafety(context: context).read(owner: base.owner, fresh: true)
    }
  }
}
