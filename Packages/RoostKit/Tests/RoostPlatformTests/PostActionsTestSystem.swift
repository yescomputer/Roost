import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import RoostText
import Synchronization
import Testing

@testable import RoostLive

enum PostActionFault: String, Sendable, CaseIterable {
  case none, materialOffline, materialEnvelope, headerOffline, headerInvalid
  case refusal, httpRefusal, partial, malformedError, missingACK, timeout, connection, cancelled
  case readFailure, wrongRead, notEligible
}
final class PostActionTestMaterial: WebClientMaterialProviding, Sendable {
  let fault: PostActionFault
  let ready = Mutex(false)
  init(_ fault: PostActionFault) { self.fault = fault }
  func material(for owner: AccountRef, profile: BrowserProfile) async throws -> WebClientMaterial {
    if ready.withLock({ $0 }) {
      if fault == .materialOffline { throw URLError(.notConnectedToInternet) }
      if fault == .materialEnvelope {
        throw RequestFailure.envelope(
          ErrorEnvelope(
            transportStatus: 403, transportFailure: nil,
            serviceErrors: [ServiceError(code: 186)], decodeIssues: [], authMode: .cookie,
            credentialRevision: 1, partialData: false))
      }
    }
    return WebClientMaterial(
      bearer: "SYNTHETIC", sessionUserID: owner.id.userID,
      scriptURL: URL(string: "https://abs.twimg.com/SYNTHETIC.js")!)
  }
  func discard(_ account: AccountID) async {}
}
struct PostActionTestTransactions: TransactionIDGenerating {
  let fault: PostActionFault
  func material(for owner: AccountRef, profile: BrowserProfile) -> String { "SYNTHETIC" }
  func transactionID(method: String, path: String, material: String) throws -> String {
    if method == "POST" {
      if fault == .headerOffline { throw URLError(.notConnectedToInternet) }
      if fault == .headerInvalid { return "" }
    }
    return "SYNTHETIC-TRANSACTION"
  }
}
actor PostActionsTestTransport: HTTPTransport {
  var fault: PostActionFault
  let material: PostActionTestMaterial
  var requests: [URLRequest] = []
  var writes = 0
  var readCount = 0
  var enabled = false
  var muted = false
  var hasMuteField = false
  var muteFieldNull = false
  var authorID = "100001"
  var detailVideos: [JSONValue]? = nil
  var detailReadFails = false
  var detailPostOverride: String? = nil
  func configureDetailPost(_ value: String?) { detailPostOverride = value }
  func configureVideoReadFailure(_ value: Bool) { detailReadFails = value }
  func configureVideos(
    _ permission: Bool?, ids: [String] = ["SYNTHETIC-video"], only: String? = nil
  ) {
    detailVideos = ids.map { id in
      var item: [String: JSONValue] = [
        "id_str": .string(id), "type": .string("video"),
        "media_url_https": .string("https://example.invalid/" + id + ".jpg"),
        "video_info": .object([
          "variants": .array([
            .object([
              "content_type": .string("video/mp4"),
              "url": .string("https://example.invalid/" + id + ".mp4"),
            ])
          ])
        ]),
      ]
      if let permission, only == nil || only == id {
        item["allow_download_status"] = .object(["allow_download": .bool(permission)])
      }
      return .object(item)
    }
  }
  var afterWrite: @Sendable () async throws -> Void = {}
  var afterRead: @Sendable (String, Int) async throws -> Void = { _, _ in }
  func replaceMuteReading(_ value: Bool) { muted = value }
  func configureMuteField(_ value: Bool) { hasMuteField = value }
  func configureMuteNull(_ value: Bool) { muteFieldNull = value }
  func configureAuthor(_ value: String) { authorID = value }
  func configureFault(_ value: PostActionFault) { fault = value }
  /// X's own value, for a write that never took effect.
  func replaceSensitiveReading(_ value: Bool) { enabled = value }
  func configureAfterWrite(_ value: @escaping @Sendable () async throws -> Void) {
    afterWrite = value
  }
  func configureAfterRead(_ value: @escaping @Sendable (String, Int) async throws -> Void) {
    afterRead = value
  }
  init(fault: PostActionFault, material: PostActionTestMaterial) {
    self.fault = fault
    self.material = material
  }
  static func tweet(_ id: String, author: String = "100001", muted: Bool? = nil) -> JSONValue {
    var legacy: [String: JSONValue] = [
      "id_str": .string(id), "user_id_str": .string(author),
      "conversation_id_str": .string("SYNTHETIC-conversation"),
      "full_text": .string("SYNTHETIC own text"),
      "created_at": .string("Wed Oct 21 01:03:00 +0000 2026"),
      "is_quote_status": .bool(false),
    ]
    if let muted { legacy["conversation_muted"] = .bool(muted) }
    return .object([
      "__typename": .string("Tweet"), "rest_id": .string(id), "legacy": .object(legacy),
      "core": .object([
        "user_results": .object([
          "result": .object([
            "__typename": .string("User"), "rest_id": .string(author),
            "core": .object([
              "name": .string("SYNTHETIC author"), "screen_name": .string("synthetic"),
            ]),
            "privacy": .object(["protected": .bool(false)]),
          ])
        ])
      ]),
    ])
  }
  static func detail(_ tweet: JSONValue, id: String) -> JSONValue {
    .object([
      "data": .object([
        "threaded_conversation_with_injections_v2": .object([
          "instructions": .array([
            .object([
              "type": .string("TimelineAddEntries"),
              "entries": .array([
                .object([
                  "entryId": .string("tweet-" + id), "sortIndex": .string("1"),
                  "content": .object([
                    "entryType": .string("TimelineTimelineItem"),
                    "itemContent": .object([
                      "itemType": .string("TimelineTweet"),
                      "tweet_results": .object(["result": tweet]),
                    ]),
                  ]),
                ])
              ]),
            ])
          ])
        ])
      ])
    ])
  }
  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    requests.append(request)
    let url = try #require(request.url)
    let op = url.lastPathComponent
    let isWrite = request.httpMethod == "POST"
    let response: JSONValue
    var status = 200
    if isWrite {
      writes += 1
      var ack: JSONValue
      if url.path.contains("timeline/feedback") {
        ack = .object(["objects": .object([:]), "response": .object([:])])
      } else if url.path.contains("mutes/conversations") {
        muted = op == "create.json"
        ack = .object([
          "id_str": .string("SYNTHETIC-post"), "text": .string("SYNTHETIC own text"),
          "created_at": .string("Wed Oct 21 01:03:00 +0000 2026"), "truncated": .bool(false),
          "favorited": .bool(false), "retweeted": .bool(false),
        ])
      } else {
        let raw = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
        enabled = raw.contains("display_sensitive_media=true")
        ack = .object(["display_sensitive_media": .bool(enabled)])
      }
      try await afterWrite()
      switch fault {
      case .timeout: throw URLError(.timedOut)
      case .connection: throw URLError(.networkConnectionLost)
      case .cancelled: throw CancellationError()
      case .refusal, .httpRefusal:
        status = fault == .httpRefusal ? 403 : 200
        response = .object(["errors": .array([.object(["code": .integer(186)])])])
      case .partial:
        var fields = ack.objectValue ?? [:]
        fields["errors"] = .array([.object(["code": .integer(186)])])
        response = .object(fields)
      case .malformedError:
        response = .object([
          "errors": .array([.object(["code": .integer(186)]), .string("SYNTHETIC-malformed")])
        ])
      case .missingACK: response = .object([:])
      default: response = ack
      }
    } else {
      readCount += 1
      try await afterRead(op, readCount)
      if writes > 0 && fault == .readFailure { throw URLError(.notConnectedToInternet) }
      if op == "TweetDetail" {
        let query = try #require(
          URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first {
            $0.name == "variables"
          }?.value)
        let values = try JSONValue.parse(Data(query.utf8))
        let id = try #require(values.at(["focalTweetId"])?.stringValue)
        if detailReadFails { throw URLError(.timedOut) }
        var tweet = Self.tweet(
          detailPostOverride ?? id, author: authorID,
          muted: hasMuteField ? (fault == .wrongRead && writes > 0 ? !muted : muted) : nil
        ).objectValue!
        if muteFieldNull {
          var legacy = tweet["legacy"]!.objectValue!
          legacy["conversation_muted"] = .null
          tweet["legacy"] = .object(legacy)
        }
        if let detailVideos {
          var legacy = tweet["legacy"]!.objectValue!
          legacy["extended_entities"] = .object(["media": .array(detailVideos)])
          tweet["legacy"] = .object(legacy)
        }
        response = Self.detail(.object(tweet), id: id)
        material.ready.withLock { $0 = true }
      } else if op == "settings.json" {
        response = .object([
          "display_sensitive_media": .bool(fault == .wrongRead && writes > 0 ? !enabled : enabled)
        ])
      } else if op == "SensitiveMediaSettingsQuery" {
        response = .object([
          "data": .object([
            "viewer": .object([
              "user_results": .object([
                "result": .object([
                  "rest_id": .string("100001"),
                  "sensitive_media_settings": .object([
                    "can_user_allow_sensitive_content": .bool(fault != .notEligible),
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
        material.ready.withLock { $0 = true }
      } else if op == "TweetActivityQuery" {
        response = .object([
          "data": .object([
            "tweet_result_by_rest_id": .object([
              "result": .object([
                "datapoints_grid": .array([
                  .object(["metric_type": .string("Impressions"), "metric_value": .integer(9)]),
                  .object(["metric_type": .string("ProfileVisits")]),
                ])
              ])
            ])
          ])
        ])
      } else {
        throw PostActionDecodeError.incomplete
      }
    }
    return NetworkResponse(url: url, status: status, body: try JSONEncoder().encode(response))
  }
}

@MainActor struct PostActionsTestSystem {
  let base: UnsentTestSystem
  let material: PostActionTestMaterial
  let transport: PostActionsTestTransport
  let context: LiveRequestContext
  let store: TimelineStore
  static func make(_ fault: PostActionFault = .none) async throws -> Self {
    let base = try await UnsentTestSystem.make()
    let material = PostActionTestMaterial(fault)
    let transport = PostActionsTestTransport(fault: fault, material: material)
    let pipeline = RequestPipeline(
      transport: transport,
      scheduler: try RequestScheduler(maximumRequests: 100, maximumPerOrigin: 20))
    let context = LiveRequestContext(
      service: base.accounts, pipeline: pipeline, webClient: material,
      transactions: BrowserMaterialCache(generator: PostActionTestTransactions(fault: fault)))
    return Self(
      base: base, material: material, transport: transport, context: context,
      store: TimelineStore(observations: context.observations))
  }
  static func feedbackTree() throws -> TimelineFeedback {
    let rows: [JSONValue] = ["root", "fewer", "relevant"].map { key in
      var value: [String: JSONValue] = [
        "feedbackType": .string(key == "root" ? "DontLike" : key),
        "prompt": .string("SYNTHETIC prompt " + key),
        "confirmation": .string("SYNTHETIC confirmation " + key),
        "hasUndoAction": .bool(true),
        "feedbackUrl": .string(
          "/2/timeline/feedback.json?feedback_type=" + (key == "root" ? "DontLike" : key)
            + "&action_metadata=SYNTHETIC%2B%2F%3D" + key),
      ]
      if key == "root" { value["childKeys"] = .array([.string("fewer"), .string("relevant")]) }
      return .object(["key": .string(key), "value": .object(value)])
    }
    return try #require(
      TimelineFeedback.decode(keys: .array([.string("root")]), actions: .array(rows)))
  }
  func seedFeedback() async throws -> FeedbackPosition {
    let query = QueryIdentity(account: base.owner.id, timeline: .home, sort: "ranked")
    let binding = try await store.bind(slotID: UUID(), query: query, account: base.owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    let tree = try Self.feedbackTree()
    let entries = ["before", "target", "duplicate", "after"].enumerated().map { index, id in
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: id), sortIndex: String(10 - index),
        content: .item(.post(.present(PostIdentity(postID: "SYNTHETIC-post")), repost: nil)),
        feedback: id == "target" ? tree : nil)
    }
    #expect(entries[1].feedback != nil)
    var delta = EntityDelta()
    var post = PostPatch(id: PostIdentity(postID: "SYNTHETIC-post"))
    post.author = .value(UserIdentity(userID: "SYNTHETIC-author"))
    post.content = .value(
      .plain(
        TextDocument(
          rawText: "SYNTHETIC retained entity", textRevision: "1", indexUnit: .unicodeScalar)))
    delta.posts = [post]
    delta.postViewers = [
      PostViewerPatch(
        account: base.owner.id, post: post.id, fields: [:], visibility: .value(.visible))
    ]
    let batch = NormalizedBatch(
      entities: delta,
      patch: TimelinePatch(query: query, direction: .refresh, instructions: [.add(entries)]),
      issues: [])
    try await store.commit(
      batch, ticket: ticket,
      lease: ticket.cookieLease(base.owner))
    let snapshot = try await store.snapshot(binding)
    #expect(snapshot.state.entries.count == 4)
    #expect(
      snapshot.state.entries.first(where: { $0.id.entryID == "target" })?.feedback != nil,
      "\(snapshot.state.entries)")
    return FeedbackPosition(binding: binding, generation: ticket.generation, entryID: "target")
  }
}

extension PostActionsTestSystem {
  /// Sends one write by route: "feedback" sends the seeded feedback's root key, "mute" mutes
  /// the synthetic conversation, and "settings" turns sensitive media on. `beforeWrite` runs
  /// just before a feedback or mute write starts, after the feedback is seeded. Nil when the
  /// feedback write left no result.
  func write(_ route: String, beforeWrite: () async throws -> Void = {}) async throws
    -> (outcome: PostActionOutcome, dispatched: Bool)?
  {
    switch route {
    case "feedback":
      let position = try await seedFeedback()
      try await beforeWrite()
      let source = LiveTimelineFeedback(context: context, store: store)
      let state = await source.perform(position, key: "root", undo: false, retryUnknown: false)
      return state?.result.map { ($0.outcome, $0.dispatched) }
    case "mute":
      try await beforeWrite()
      let result = await LivePostActions(context: context).change(
        true, post: PostIdentity(postID: "SYNTHETIC-post"),
        conversation: PostIdentity(postID: "SYNTHETIC-conversation"), owner: base.owner)
      return (result.outcome, result.dispatched)
    default:
      let result = await LiveSensitiveMediaSettings(
        context: context,
        journal: SensitiveSettingsJournal(
          root: try ApplicationSupportRoot.temporaryForTesting(base.root))
      ).change(true, owner: base.owner)
      return (result.outcome, result.dispatched)
    }
  }
}
