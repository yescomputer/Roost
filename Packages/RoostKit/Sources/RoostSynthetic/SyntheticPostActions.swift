#if DEBUG
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostLive
  import RoostPlatform
  import RoostProtocol

  actor SyntheticPostActions: SensitiveMediaSettingsChanging, ConversationMuting,
    PostAnalyticsReading
  {
    let service: AccountService
    let mode: String
    private var preferences: [AccountID: Bool] = [:]
    private var mutes: [AccountRef: [PostIdentity: PostActionResult<Bool>]] = [:]
    init(service: AccountService, mode: String = "success") {
      self.service = service
      self.mode = mode
    }
    func read(owner: AccountRef) async throws -> SensitiveMediaSettings {
      let lease = try await service.beginRequest(owner: owner, scope: .page)
      try await service.validateRequest(lease)
      await service.finishRequest(lease)
      if mode == "settings-error" { throw URLError(.notConnectedToInternet) }
      if mode == "settings-unknown" { return .init() }
      return .init(
        displaySensitiveMedia: preferences[owner.id] ?? false,
        canAllow: mode != "settings-ineligible",
        adult: .warn, other: .warn, violent: .warn)
    }
    func change(_ enabled: Bool, owner: AccountRef) async -> PostActionResult<
      SensitiveMediaSettings
    > {
      do {
        let current = try await read(owner: owner)
        guard current.canAllow == true else {
          return .init(outcome: .notSent(.unavailable), dispatched: false)
        }
        preferences[owner.id] = enabled
        var updated = current
        updated.displaySensitiveMedia = enabled
        return .init(
          outcome: .confirmed(.ack), dispatched: true, value: updated)
      } catch { return .init(outcome: .notSent(.unavailable), dispatched: false) }
    }
    func change(_ muted: Bool, post: PostIdentity, conversation: PostIdentity, owner: AccountRef)
      async -> PostActionResult<Bool>
    {
      do {
        let observation = try service.observations.begin(owner)
        _ = try await read(owner: owner)
        let result = PostActionResult(
          outcome: .confirmed(.ack), dispatched: true, value: muted, observation: observation)
        mutes[owner, default: [:]][conversation] = result
        return result
      } catch { return .init(outcome: .notSent(.unavailable), dispatched: false) }
    }
    func muteState(_ conversation: PostIdentity, owner: AccountRef) async -> PostActionResult<Bool>?
    {
      mutes[owner]?[conversation]
    }
    func analytics(_ post: PostIdentity, createdAt: Date?, owner: AccountRef) async throws
      -> PostAnalytics
    {
      _ = try await read(owner: owner)
      return try PostAnalytics.decode(
        JSONValue.parse(
          Data(
            #"{"tweet_result_by_rest_id":{"result":{"datapoints_grid":[{"metric_type":"Impressions","metric_value":9},{"metric_type":"Engagements","metric_value":3},{"metric_type":"DetailExpands"},{"metric_type":"ProfileVisits","metric_value":null},{"metric_type":"LinkClicks","metric_value":0},{"metric_type":"Follows"}]}}}"#
              .utf8)))
    }
  }
  actor SyntheticTimelineFeedback: TimelineFeedbackServing {
    let store: TimelineStore
    var states: [FeedbackPosition: FeedbackState] = [:]
    init(store: TimelineStore) { self.store = store }
    func state(_ position: FeedbackPosition) -> FeedbackState? { states[position] }
    func perform(_ position: FeedbackPosition, key: String?, undo: Bool, retryUnknown: Bool) async
      -> FeedbackState?
    {
      guard position.binding.query.timeline == .home, position.binding.query.sort == "ranked",
        let snapshot = try? await store.snapshot(position.binding),
        snapshot.state.generation == position.generation,
        let tree = snapshot.state.entries.first(where: { $0.id.entryID == position.entryID })?
          .feedback
      else { return nil }
      var value = states[position] ?? FeedbackState(position: position, tree: tree)
      if undo {
        guard !value.stack.isEmpty else { return value }
        value.stack.removeLast()
      } else {
        guard let key, value.choices.contains(where: { $0.id == key }) else { return value }
        value.stack.append(key)
      }
      value.result = .init(outcome: .confirmed(.ack), dispatched: true, value: !value.stack.isEmpty)
      value.restored = undo && value.stack.isEmpty ? true : nil
      states[position] = value
      return value
    }
  }
  nonisolated enum SyntheticFeedbackTree {
    static var value: TimelineFeedback? {
      let rows: [JSONValue] = ["root", "fewer", "relevant"].map { key in
        var action: [String: JSONValue] = [
          "feedbackType": .string(key), "prompt": .string("SYNTHETIC " + key),
          "confirmation": .string("SYNTHETIC feedback accepted"), "hasUndoAction": .bool(true),
          "feedbackUrl": .string(
            "/2/timeline/feedback.json?feedback_type=" + key + "&action_metadata=SYNTHETIC-" + key),
        ]
        if key == "root" { action["childKeys"] = .array([.string("fewer"), .string("relevant")]) }
        return .object(["key": .string(key), "value": .object(action)])
      }
      return TimelineFeedback.decode(keys: .array([.string("root")]), actions: .array(rows))
    }
  }
#endif
