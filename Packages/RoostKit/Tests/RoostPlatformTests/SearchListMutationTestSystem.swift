import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import Synchronization
import Testing

actor SearchListMutationTransport: HTTPTransport {
  let owner: AccountRef
  var safety = SearchSafety(optInBlocking: true, optInFiltering: true)
  var muted = false
  var mediaID: String?
  var listOwner: String
  var fault: PostActionFault = .none
  var faultOperation: String?
  var requests: [URLRequest] = []
  var writes: [String] = []
  var after: @Sendable (String, Bool) async throws -> Void = { _, _ in }
  var holdPath: String?
  let held = TestEvents<Void>()
  let release = TestSuspension()
  var processing: [ProcessingState] = [.succeeded]
  var processingIndex = 0
  var removeMuting = false
  var removeBanner = false
  var deleted = false
  var retainDeleted = false
  var listName: String?
  var mismatchedMediaOperation: String?
  var fixtureReplies: [String: (Int, JSONValue)] = [:]
  var rotatingOperations: Set<String> = []
  init(owner: AccountRef) {
    self.owner = owner
    listOwner = owner.id.userID
  }
  func configure(
    _ fault: PostActionFault = .none, operation: String? = nil,
    after: @escaping @Sendable (String, Bool) async throws -> Void = { _, _ in }
  ) {
    self.fault = fault
    faultOperation = operation
    self.after = after
  }
  func setSafety(_ value: SearchSafety) { safety = value }
  func setOwner(_ value: String) { listOwner = value }
  func retainDeletion(_ enabled: Bool) { retainDeleted = enabled }
  func setName(_ value: String) { listName = value }
  func setMuted(_ value: Bool) { muted = value }
  func setMedia(_ value: String?) { mediaID = value }
  func mismatchMedia(on operation: String) { mismatchedMediaOperation = operation }
  func reply(_ operation: String, status: Int, payload: JSONValue) {
    fixtureReplies[operation] = (status, payload)
  }
  func missing(muting: Bool = false, banner: Bool = false) {
    removeMuting = muting
    removeBanner = banner
  }
  func arm(_ path: String) { holdPath = path }
  /// Answers these operations with a changed Cookie, as X's hosts do now and then.
  func rotateCookies(on operations: Set<String>) { rotatingOperations = operations }
  func setProcessing(_ values: [ProcessingState]) {
    processing = values
    processingIndex = 0
  }
  func upload(
    _ request: URLRequest, fromFile file: URL, maximumBytes: Int,
    progress: (@Sendable (Int64) -> Void)? = nil
  ) async throws
    -> NetworkResponse
  {
    #expect(try Data(contentsOf: file).count > 0)
    return try await send(request, maximumBytes: maximumBytes)
  }
  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    requests.append(request)
    let url = try #require(request.url)
    let args = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let command = args.first { $0.name == "command" }?.value
    let op = command ?? url.lastPathComponent
    let write = request.httpMethod == "POST"
    let isTarget =
      faultOperation == nil
      ? !["INIT", "APPEND", "FINALIZE", "STATUS"].contains(op) : faultOperation == op
    let activeFault = isTarget ? fault : .none
    if write { writes.append(op) }
    DebugTransportDispatch.onTransportDispatch?()
    var list = SearchListReadTransport.list(owner: owner).objectValue!
    if let listName { list["name"] = .string(listName) }
    list["user_results"] = .object(["result": .object(["rest_id": .string(listOwner)])])
    list["muting"] = removeMuting ? nil : .bool(muted)
    list["custom_banner_media"] = nil
    list["custom_banner_media_results"] = nil
    if let mediaID, !removeBanner {
      let value: JSONValue = .object([
        "media_id": .string(mediaID),
        "media_info": .object([
          "original_img_url": .string("https://pbs.twimg.com/media/SYNTHETIC-banner.png")
        ]),
      ])
      list["custom_banner_media"] = value
      list["custom_banner_media_results"] = .object(["result": value])
    } else if removeBanner {
      list["default_banner_media"] = nil
    }
    let payload: JSONValue
    var status = 200
    var empty = false
    if op == "searchSafetyReadonly" {
      if !writes.isEmpty && activeFault == .readFailure { throw URLError(.notConnectedToInternet) }
      if !writes.isEmpty && activeFault == .wrongRead {
        payload = .object([
          "optInBlocking": .bool(!safety.optInBlocking),
          "optInFiltering": .bool(!safety.optInFiltering),
        ])
      } else {
        payload = try JSONValue.parse(JSONEncoder().encode(safety))
      }
    } else if op == "ListByRestId" {
      if !writes.isEmpty && activeFault == .readFailure { throw URLError(.notConnectedToInternet) }
      if !writes.isEmpty && activeFault == .wrongRead {
        list["muting"] = .bool(!muted)
        let custom: JSONValue = .object([
          "media_id": .string("SYNTHETIC-wrong-media"),
          "media_info": .object([
            "original_img_url": .string("https://pbs.twimg.com/media/SYNTHETIC-wrong.png")
          ]),
        ])
        list["custom_banner_media"] = custom
        list["custom_banner_media_results"] = .object(["result": custom])
      }
      if deleted && !retainDeleted {
        list = [
          "id": .string("SYNTHETIC-node"), "id_str": .string("SYNTHETIC-list"),
          "facepile_urls": .array([]),
        ]
      }
      payload = .object(["data": .object(["list": .object(list)])])
    } else if op == "DeleteList" {
      deleted = true
      payload = .object(["data": .object(["list_delete": .string("Done")])])
    } else if ["MuteList", "UnmuteList"].contains(op) {
      muted = op == "MuteList"
      payload = .object(["data": .object(["list": .string("Done")])])
    } else if op == "searchSafety" {
      safety = try JSONDecoder().decode(SearchSafety.self, from: request.httpBody ?? Data())
      payload = .object([:])
      empty = true
    } else if op == "EditListBanner" || op == "DeleteListBanner" {
      let body = try JSONValue.parse(request.httpBody ?? Data())
      mediaID = op == "EditListBanner" ? body.at(["variables", "mediaId"])?.stringValue : nil
      // X answers the banner write with the list as it now is.
      if let mediaID {
        let value: JSONValue = .object([
          "media_id": .string(mediaID),
          "media_info": .object([
            "original_img_url": .string("https://pbs.twimg.com/media/SYNTHETIC-banner.png")
          ]),
        ])
        list["custom_banner_media"] = value
        list["custom_banner_media_results"] = .object(["result": value])
      } else {
        list["custom_banner_media"] = nil
        list["custom_banner_media_results"] = nil
      }
      payload = .object(["data": .object(["list": .object(list)])])
    } else if op == "SensitiveMediaSettingsQuery" {
      payload = .object([
        "data": .object([
          "viewer": .object([
            "user_results": .object([
              "result": .object([
                "rest_id": .string(owner.id.userID),
                "sensitive_media_settings": .object([
                  "can_user_allow_sensitive_content": .bool(true),
                  "sensitive_media_settings": .object([
                    "view_adult_content": .string("Warn"), "view_other_content": .string("Warn"),
                    "view_violent_content": .string("Warn"),
                  ]),
                ]),
              ])
            ])
          ])
        ])
      ])
    } else if op == "fetchDownloadSettingAllowedQuery" {
      payload = .object([
        "data": .object(["user_preferences": .object(["allow_video_downloads": .bool(false)])])
      ])
    } else if op == "INIT" {
      status = 202
      payload = .object(["media_id_string": .string("SYNTHETIC-media")])
    } else if op == "APPEND" {
      status = 204
      payload = .object([:])
      empty = true
    } else if op == "FINALIZE" || op == "STATUS" {
      if op == "FINALIZE" { status = 201 }
      let state = processing[min(processingIndex, processing.count - 1)]
      processingIndex += 1
      var values: [String: JSONValue] = [
        "media_id_string": .string(
          mismatchedMediaOperation == op ? "SYNTHETIC-unrelated-media" : "SYNTHETIC-media")
      ]
      let value: String
      switch state {
      case .succeeded: value = "succeeded"
      case .failed: value = "failed"
      case .pending: value = "pending"
      case .inProgress: value = "in_progress"
      }
      values["processing_info"] = .object([
        "state": .string(value), "check_after_secs": .integer(0),
      ])
      payload = .object(values)
    } else {
      throw URLError(.badURL)
    }
    var response = payload
    if (write || op == "STATUS") && isTarget {
      switch activeFault {
      case .timeout: throw URLError(.timedOut)
      case .connection: throw URLError(.networkConnectionLost)
      case .cancelled: throw CancellationError()
      case .refusal, .httpRefusal:
        status = activeFault == .httpRefusal ? 403 : 200
        empty = false
        response = .object(["errors": .array([.object(["code": .integer(186)])])])
      case .missingACK:
        response = .object([:])
        empty = false
      default: break
      }
    }
    try await after(op, write)
    if let fixture = fixtureReplies[op] {
      status = fixture.0
      response = fixture.1
      empty = false
    }
    let headers =
      rotatingOperations.contains(op)
      ? ["Set-Cookie": "roost_rotation=\(requests.count); Domain=.x.com; Path=/; Secure"] : [:]
    let result = NetworkResponse(
      url: url, status: status, headers: headers,
      body: empty ? Data() : try JSONEncoder().encode(response))
    if holdPath == op {
      holdPath = nil
      held.send(())
      try await release.wait()
    }
    return result
  }
}

extension SearchListMutationTransport: DebugTransportDispatchReporting {}

@MainActor struct SearchListMutationSystem {
  let base: UnsentTestSystem
  let transport: SearchListMutationTransport
  let context: LiveRequestContext
  let journal: ListBannerJournal
  static func make(_ fault: PostActionFault = .none) async throws -> Self {
    let base = try await UnsentTestSystem.make()
    let transport = SearchListMutationTransport(owner: base.owner)
    let material = PostActionTestMaterial(fault)
    material.ready.withLock { $0 = true }
    let context = LiveRequestContext(
      service: base.accounts,
      pipeline: RequestPipeline(
        transport: transport,
        scheduler: try RequestScheduler(maximumRequests: 200, maximumPerOrigin: 30)),
      webClient: material,
      transactions: BrowserMaterialCache(generator: PostActionTestTransactions(fault: fault)))
    let journal = ListBannerJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(base.root))
    try journal.synchronize([base.owner])
    await transport.configure(fault)
    return Self(base: base, transport: transport, context: context, journal: journal)
  }
}
