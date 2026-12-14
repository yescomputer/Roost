import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import Synchronization
import Testing

actor NotificationFilterTestTransport: HTTPTransport {
  let owner: AccountRef
  var joined = false
  var joinReason: String? = "ViewerIsMember"
  var pinnedSetting: String? = "Enabled"
  var spaceSetting: String? = "Enabled"
  var readStatus = 200
  func setJoined(_ value: Bool) { joined = value }
  func setMembershipReason(_ value: String?) {
    joined = true
    joinReason = value
  }
  func setPinned(_ value: String?) { pinnedSetting = value }
  func setSpace(_ value: String?) { spaceSetting = value }
  func setReadStatus(_ value: Int) { readStatus = value }
  var quality = true
  var sensitive = false
  func setSensitive(_ value: Bool) { sensitive = value }
  var advanced: [String: Bool] = Dictionary(
    uniqueKeysWithValues: AdvancedNotificationFilter.allCases.map { ($0.rawValue, false) })
  var words: [JSONValue] = []
  var requests: [URLRequest] = []
  var writes = 0
  var identity = 0
  var fault: PostActionFault = .none
  var faultAfterWrites = 0
  var deletedWords: [JSONValue] = []
  var identityMode: String?
  func setIdentityMode(_ value: String?) { identityMode = value }
  var hold: String?
  let held = TestEvents<Void>()
  let release = TestSuspension()
  var after: @Sendable (Bool) async throws -> Void = { _ in }
  init(owner: AccountRef) { self.owner = owner }
  func configure(
    _ fault: PostActionFault, after: @escaping @Sendable (Bool) async throws -> Void = { _ in }
  ) {
    self.fault = fault
    faultAfterWrites = writes
    self.after = after
  }
  func setAdvanced(_ value: [String: Bool]) { advanced = value }
  func setWords(_ value: [JSONValue]) { words = value }
  func setQuality(_ value: Bool) { quality = value }
  func arm(_ key: String) { hold = key }
  func fields(_ request: URLRequest) -> [String: String] {
    let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
    let query = URLComponents(string: "https://example.invalid/?" + body)?.queryItems ?? []
    return Dictionary(query.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, v in v })
  }
  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    let url = try #require(request.url)
    let write = request.httpMethod == "POST"
    requests.append(request)
    DebugTransportDispatch.onTransportDispatch?()
    if write { writes += 1 }
    let path = url.path
    let form = fields(request)
    var payload: JSONValue
    var status = 200
    if !write, writes > faultAfterWrites, fault == .readFailure {
      throw URLError(.notConnectedToInternet)
    }
    if write, ![.refusal, .httpRefusal].contains(fault) {
      if path.contains("keywords/create") || path.contains("keywords/update") {
        let old = words.first { $0.at(["id"])?.stringValue == form["id"] }
        let text = form["keyword"] ?? old?.at(["keyword"])?.stringValue ?? "SYNTHETIC-word"
        words.removeAll { $0.at(["id"])?.stringValue == form["id"] }
        identity += 1
        let created: Int64 = 1_000_000 + Int64(identity) * 10
        let duration = form["duration"].flatMap(Int64.init)
        let until: JSONValue
        if form["duration"] == nil {
          until = old?.at(["valid_until"]) ?? .null
        } else {
          let base = old?.at(["valid_until"])?.stringValue.flatMap(Int64.init) ?? created
          until = duration.map { .string(String(base + $0)) } ?? .null
        }
        let word: JSONValue = .object([
          "id": .string("SYNTHETIC-word-\(identity)"), "keyword": .string(text),
          "created_at": .string(String(created)), "valid_from": .null,
          "valid_until": until,
          "mute_surfaces": .array(
            (form["mute_surfaces"] ?? "").split(separator: ",").map { .string(String($0)) }),
          "mute_options": .array(
            (form["mute_options"] ?? "").split(separator: ",").map { .string(String($0)) }),
        ])
        words.append(word)
      } else if path.contains("keywords/destroy") {
        deletedWords = words
        words.removeAll { $0.at(["id"])?.stringValue == form["ids"] }
      } else if path.contains("advanced_filters") {
        for field in AdvancedNotificationFilter.allCases {
          if let value = form[field.rawValue] { advanced[field.rawValue] = value == "true" }
        }
      } else if path.contains("account/settings") {
        quality = form["universal_quality_filtering"] == "enabled"
      }
    }
    if write, let identityMode, writes > faultAfterWrites, path.contains("keywords/") {
      let source = words.first ?? deletedWords.first
      if let source, var fields = source.objectValue {
        switch identityMode {
        case "same-id":
          if path.contains("destroy") {
            words = deletedWords
          } else if let id = form["id"] {
            fields["id"] = .string(id)
            words = [.object(fields)]
          }
        case "old-and-new", "same-keyword-many":
          var second = fields
          second["id"] = .string("SYNTHETIC-conflicting-identity")
          if path.contains("update"), let old = form["id"] { fields["id"] = .string(old) }
          words = [.object(fields), .object(second)]
        case "missing-id":
          fields["id"] = nil
          words = [.object(fields)]
        case "keyword-absent": words = []
        case "wrong-options":
          fields["mute_options"] = .array([])
          words = [.object(fields)]
        case "wrong-expiry":
          fields["valid_until"] = .string("100000000000")
          words = [.object(fields)]
        default: break
        }
      }
    }
    if path.contains("keywords/discouraged") {
      payload = .object(["discouraged_keywords": .array([.string("the")])])
    } else if path.contains("keywords/") {
      payload = .object(["muted_keywords": .array(words)])
    } else if path.contains("advanced_filters") {
      payload = .object(advanced.mapValues(JSONValue.bool))
    } else if path.contains("account/settings") {
      payload = .object([
        "universal_quality_filtering_enabled": .string(quality ? "enabled" : "disabled"),
        "display_sensitive_media": .bool(sensitive),
      ])
    } else if path.contains("CommunitiesMembershipsSlice") {
      payload = .object([
        "data": .object([
          "viewer": .object([
            "user_results": .object([
              "result": .object([
                "community_memberships_slice": .object([
                  "items_results": .array(
                    joined
                      ? [
                        .object([
                          "result": .object([
                            "id_str": .string("SYNTHETIC-community"), "name": .string("SwiftUI"),
                            "actions": .object([
                              "join_action_result": .object(
                                joinReason.map { ["reason": .string($0)] } ?? [:])
                            ]),
                          ])
                        ])
                      ] : []), "slice_info": .object([:]),
                ])
              ])
            ])
          ])
        ])
      ])
    } else if path.contains("NotificationSettingsModalQuery") {
      payload = .object([
        "data": .object([
          "communityResults": .object([
            "result": .object([
              "id": .string(Data("Community:SYNTHETIC-community".utf8).base64EncodedString()),
              "notification_settings": .array(
                (pinnedSetting.map {
                  [
                    .object([
                      "notification_type": .string("PinnedTweet"),
                      "notification_setting": .string($0),
                    ])
                  ]
                } ?? [])
                  + (spaceSetting.map {
                    [
                      .object([
                        "notification_type": .string("SpaceStarted"),
                        "notification_setting": .string($0),
                      ])
                    ]
                  } ?? [])),
            ])
          ])
        ])
      ])
    } else {
      throw URLError(.badURL)
    }
    if write {
      switch fault {
      case .timeout: throw URLError(.timedOut)
      case .connection: throw URLError(.networkConnectionLost)
      case .cancelled: throw CancellationError()
      case .refusal, .httpRefusal:
        status = fault == .refusal ? 200 : 403
        payload = .object(["errors": .array([.object(["code": .integer(186)])])])
      case .missingACK: payload = .object([:])
      default: break
      }
    }
    if !write { status = readStatus }
    try await after(write)
    let response = NetworkResponse(
      url: url, status: status,
      body: try JSONEncoder().encode(payload))
    let key =
      write
      ? "POST"
      : path.contains("keywords/")
        ? "keywords"
        : path.contains("advanced_filters")
          ? "advanced" : path.contains("NotificationSettingsModalQuery") ? "community" : "quality"
    if hold == key {
      hold = nil
      held.send(())
      try await release.wait()
    }
    return response
  }
}
extension NotificationFilterTestTransport: DebugTransportDispatchReporting {}

@MainActor struct NotificationFilterTestSystem {
  let base: UnsentTestSystem
  let transport: NotificationFilterTestTransport
  let context: LiveRequestContext
  let pipeline: RequestPipeline
  let journal: MutedKeywordJournal
  let keywords: LiveMutedKeywords
  let settings: LiveNotificationSettings
  static func make(_ fault: PostActionFault = .none) async throws -> Self {
    let base = try await UnsentTestSystem.make()
    let transport = NotificationFilterTestTransport(owner: base.owner)
    await transport.configure(fault)
    let material = PostActionTestMaterial(fault)
    material.ready.withLock { $0 = true }
    let pipeline = try RequestPipeline(
      transport: transport,
      scheduler: RequestScheduler(maximumRequests: 200, maximumPerOrigin: 30))
    let context = LiveRequestContext(
      service: base.accounts, pipeline: pipeline,
      webClient: material,
      transactions: BrowserMaterialCache(generator: PostActionTestTransactions(fault: fault)))
    let journal = MutedKeywordJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(base.root))
    try journal.synchronize([base.owner])
    return Self(
      base: base, transport: transport, context: context, pipeline: pipeline, journal: journal,
      keywords: LiveMutedKeywords(context: context, journal: journal),
      settings: LiveNotificationSettings(context: context))
  }
  /// The receipt a write leaves when X's answer arrived but the write could not be closed: it
  /// records the acknowledged word, and the result stays unknown until a later read.
  func loseAcknowledgedAnswer() async throws {
    guard var receipt = try journal.pending(owner: base.owner) else { return }
    let words = try MutedKeyword.list(.object(["muted_keywords": .array(await transport.words)]))
    receipt.acknowledged = words.first { $0.keyword == receipt.intent.keyword }
    try journal.update(receipt, owner: base.owner)
  }
  /// The keyword journal as a relaunch finds it: reopened from disk for `owner`, the system's
  /// owner unless given.
  func reopenedJournal(for owner: AccountRef? = nil) throws -> MutedKeywordJournal {
    let journal = MutedKeywordJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(base.root))
    try journal.synchronize([owner ?? base.owner])
    return journal
  }
  /// A keyword source over the journal reopened from disk, as a relaunched app builds it.
  func coldKeywords(for owner: AccountRef? = nil) throws -> LiveMutedKeywords {
    LiveMutedKeywords(context: context, journal: try reopenedJournal(for: owner))
  }
  /// Creates the word with `created` expiry and reads it back, then sends an update to `updated`
  /// that times out after dispatch, so its outcome stays unknown. `identityMode` sets how the
  /// transport answers before the update; `acknowledged` records X's lost answer in the receipt.
  func unknownUpdate(
    created: MutedKeywordDuration = .forever, updated: MutedKeywordDuration = .day,
    identityMode: String? = nil, acknowledged: Bool = false
  ) async throws -> (old: MutedKeyword, result: PostActionResult<[MutedKeyword]>) {
    _ = await keywords.change(
      .create, intent: Self.intent(created), target: nil, owner: base.owner)
    let old = try #require(try await keywords.read(owner: base.owner).value.first)
    await transport.configure(.timeout)
    if let identityMode { await transport.setIdentityMode(identityMode) }
    let result = await keywords.change(
      .update, intent: Self.intent(updated), target: old, owner: base.owner)
    if acknowledged { try await loseAcknowledgedAnswer() }
    return (old, result)
  }
  /// Sends one filter write: a keyword create, update or destroy of `target` with a one-day
  /// intent, quality filtering off, or the new-users filter on. Writes go through `keywords` and
  /// `settings` when given, else through the system's own services.
  func write(
    _ route: String, target: MutedKeyword?, keywords: LiveMutedKeywords? = nil,
    settings: LiveNotificationSettings? = nil
  ) async -> (outcome: PostActionOutcome, dispatched: Bool) {
    if let operation = MutedKeywordOperation(rawValue: route) {
      let result = await (keywords ?? self.keywords).change(
        operation, intent: Self.intent(.day), target: target, owner: base.owner)
      return (result.outcome, result.dispatched)
    } else if route == "quality" {
      let result = await (settings ?? self.settings).changeQuality(false, owner: base.owner)
      return (result.outcome, result.dispatched)
    } else {
      let result = await (settings ?? self.settings).changeAdvanced(
        .newUsers, value: true, owner: base.owner)
      return (result.outcome, result.dispatched)
    }
  }
  static func intent(_ duration: MutedKeywordDuration = .forever) -> MutedKeywordIntent {
    .init(
      keyword: "SYNTHETIC-tamarisk", surfaces: MutedKeywordSurface.allCases,
      excludeFollowing: true, duration: duration)
  }
}
