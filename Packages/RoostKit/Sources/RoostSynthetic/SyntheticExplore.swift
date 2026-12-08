#if DEBUG
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostLive
  import RoostPlatform
  import RoostProtocol

  /// Artificial public data for native UI source tests. No X request is made.
  actor SyntheticExplore: ExploreDiscovering, ExploreSettingsChanging {
    let service: AccountService
    let mode: String
    var values: [AccountRef: ExploreSettings] = [:]
    var originals: [AccountRef: ExploreSettings] = [:]
    var catalogs: [AccountRef: ExploreLocationSelection] = [:]
    var pending: [AccountRef: PostActionResult<ExploreSettings>] = [:]
    var pendingRestores: Set<AccountRef> = []
    var failedRestores: Set<AccountRef> = []
    nonisolated let writableFields: Set<String> = [
      "places", "use_current_location", "use_personalized_trends",
    ]
    init(service: AccountService, mode: String) {
      self.service = service
      self.mode = mode
    }
    func retain(_ owners: Set<AccountRef>) {
      values = values.filter { owners.contains($0.key) }
      originals = originals.filter { owners.contains($0.key) }
      catalogs = catalogs.filter { owners.contains($0.key) }
      pending = pending.filter { owners.contains($0.key) }
      pendingRestores.formIntersection(owners)
      failedRestores.formIntersection(owners)
    }
    func validate(_ owner: AccountRef) async throws {
      let lease = try await service.beginRequest(owner: owner, scope: .background)
      do {
        try await service.validateRequest(lease)
        await service.finishRequest(lease)
      } catch {
        await service.finishRequest(lease)
        throw error
      }
      if mode == "read-error" { throw URLError(.notConnectedToInternet) }
    }
    func overview(owner: AccountRef) async throws -> ExploreRead<ExploreOverview> {
      try await validate(owner)
      return .init(
        value: try ExploreOverview.decode(Self.overview),
        observation: try service.observations.begin(owner))
    }
    func story(_ id: String, owner: AccountRef) async throws -> ExploreRead<ExploreStory> {
      try await validate(owner)
      guard id == "SYNTHETIC-story" else { throw ExploreError.staleTarget }
      return .init(
        value: try ExploreStory.decode(Self.story, id: id),
        observation: try service.observations.begin(owner))
    }
    func read(owner: AccountRef, fresh: Bool) async throws -> ExploreRead<ExploreSettings> {
      try await validate(owner)
      if fresh {
        pending[owner] = nil
        if pendingRestores.remove(owner) != nil { originals[owner] = nil }
      }
      return .init(
        value: try values[owner] ?? ExploreSettings.decode(Self.settings),
        observation: try service.observations.begin(owner), blocked: pending[owner] != nil)
    }
    func locations(prefix: String, owner: AccountRef) async throws -> ExploreLocationSelection {
      try await validate(owner)
      let result = ExploreLocationSelection(
        owner: owner, prefix: prefix,
        choices: mode == "empty"
          ? []
          : [
            ExploreLocation(id: "SYNTHETIC-maple", name: "SYNTHETIC Maple", type: "Country"),
            ExploreLocation(id: "SYNTHETIC-maple-city", name: "SYNTHETIC Maple", type: "City"),
          ])
      catalogs[owner] = result
      return result
    }
    func change(_ field: ExploreSetting, to value: Bool, owner: AccountRef) async
      -> PostActionResult<ExploreSettings>
    {
      await write(field.rawValue, .bool(value), owner: owner)
    }
    func select(
      _ location: ExploreLocation, from selection: ExploreLocationSelection, owner: AccountRef
    ) async -> PostActionResult<ExploreSettings> {
      guard catalogs[owner] == selection, selection.owner == owner,
        selection.choices.contains(location)
      else { return .init(outcome: .notSent(.unavailable), dispatched: false) }
      return await write(
        "places",
        .array([.object(["name": .string(location.name), "place_id": .string(location.id)])]),
        owner: owner)
    }
    func clearPlaces(owner: AccountRef) async -> PostActionResult<ExploreSettings> {
      await write("places", .array([]), owner: owner)
    }
    func restorePlaces(owner: AccountRef) async -> PostActionResult<ExploreSettings> {
      guard let original = originals[owner] else {
        return .init(outcome: .notSent(.unavailable), dispatched: false)
      }
      if ["restore-cooldown", "restore-offline"].contains(mode),
        failedRestores.insert(owner).inserted
      {
        return .init(
          outcome: .notSent(mode == "restore-offline" ? .offline : .unavailable),
          dispatched: false, localRetryAfter: mode == "restore-cooldown" ? .seconds(12) : nil)
      }
      let result = await write("places", .array(original.places), owner: owner, restoring: true)
      if case .confirmed = result.outcome { originals[owner] = nil }
      return result
    }
    func placesRecovery(owner: AccountRef, matching value: ExploreSettings?)
      -> ExplorePlacesRecovery
    {
      if pending[owner] != nil { return .awaitingRead }
      guard originals[owner] != nil else { return .unavailable }
      return values[owner]?.places == value?.places ? .available : .conflict
    }
    private func write(
      _ key: String, _ value: JSONValue, owner: AccountRef, restoring: Bool = false
    ) async
      -> PostActionResult<ExploreSettings>
    {
      if let pending = pending[owner] { return pending }
      do {
        try await validate(owner)
        let before = try values[owner] ?? ExploreSettings.decode(Self.settings)
        var fields = Self.settings.objectValue ?? [:]
        fields["places"] = .array(before.places)
        fields["use_current_location"] = .bool(before.useCurrentLocation)
        fields["use_personalized_trends"] = .bool(before.usePersonalizedTrends)
        fields[key] = value
        if mode == "refusal" { return .init(outcome: .refused([186]), dispatched: true) }
        let after = try ExploreSettings.decode(.object(fields))
        if key == "places", !restoring { originals[owner] = before }
        values[owner] = after
        if mode == "unknown" {
          let result = PostActionResult<ExploreSettings>(outcome: .unknown, dispatched: true)
          pending[owner] = result
          if restoring { pendingRestores.insert(owner) }
          return result
        }
        return .init(
          outcome: .confirmed(.ack), dispatched: true, value: after,
          observation: try service.observations.begin(owner))
      } catch { return .init(outcome: .notSent(.unavailable), dispatched: false) }
    }
    nonisolated static var settings: JSONValue {
      .object([
        "is_stories_available": .bool(false), "is_unified_trends": .bool(true),
        "places": .array([]),
        "use_current_location": .bool(true), "use_fun_mode_stories": .bool(false),
        "use_personalized_trends": .bool(true),
      ])
    }
    nonisolated static func descriptor(_ id: String, _ label: String) -> JSONValue {
      .object([
        "id": .string(id), "labelText": .string(label), "refreshIntervalSec": .integer(1200),
        "timeline": .object(["id": .string("SYNTHETIC-" + id)]),
      ])
    }
    nonisolated static var overview: JSONValue {
      let first = descriptor("for_you", "For you")
      return .object([
        "explore_page": .object([
          "body": .object([
            "__typename": .string("SegmentedTimelines"), "initialTimeline": first,
            "timelines": .array([
              first, descriptor("trending", "Trending"), descriptor("news", "News"),
              descriptor("sports", "Sports"), descriptor("entertainment", "Entertainment"),
            ]),
          ])
        ])
      ])
    }
    nonisolated static var story: JSONValue {
      let timelines: [JSONValue] = ["Top", "Latest"].map { label in
        .object([
          "label": .string(label),
          "post_timeline": .object(["id": .string("SYNTHETIC-" + label.lowercased())]),
        ])
      }
      let article: JSONValue = .object([
        "title": .string("SYNTHETIC Maple discovery"),
        "article_text": .object([
          "text": .string("SYNTHETIC summary. https://grok.com is plain text.")
        ]),
      ])
      let result: JSONValue = .object([
        "rest_id": .string("SYNTHETIC-story"),
        "contexts": .object(["topics": .array([.string("SYNTHETIC science")])]),
        "page": .object(["article": article, "post_timelines": .array(timelines)]),
      ])
      return .object(["ai_trend_by_rest_id": .object(["result": result])])
    }
    nonisolated static var rows: [JSONValue] {
      let info: JSONValue = .object([
        "feedbackKeys": .array(TrendFeedbackKind.allCases.map { .string($0.rawValue) }),
        "feedbackMetadata": .string("SYNTHETIC-metadata"),
      ])
      return [
        .object([
          "entryId": .string("SYNTHETIC-trend"), "sortIndex": .string("99999999"),
          "content": .object([
            "entryType": .string("TimelineTimelineItem"), "feedbackInfo": info,
            "itemContent": .object([
              "itemType": .string("TimelineTrend"), "name": .string("SYNTHETIC Maple news"),
              "trend_metadata": .object([
                "domain_context": .string("SYNTHETIC science"),
                "meta_description": .string("123 posts"),
              ]), "trend_url": .object(["url": .string("twitter://trending/SYNTHETIC-story")]),
            ]),
          ]),
        ]),
        .object([
          "entryId": .string("SYNTHETIC-frame"), "sortIndex": .string("99999998"),
          "content": .object([
            "entryType": .string("TimelineTimelineItem"),
            "itemContent": .object([
              "itemType": .string("TimelineFrame"), "payload": .string("SYNTHETIC opaque"),
            ]),
          ]),
        ]),
        .object([
          "entryId": .string("SYNTHETIC-ad"), "sortIndex": .string("99999997"),
          "promotedMetadata": .object([:]),
          "content": .object([
            "entryType": .string("TimelineTimelineItem"),
            "itemContent": .object([
              "itemType": .string("TimelineTrend"), "name": .string("SYNTHETIC promoted hidden"),
            ]),
          ]),
        ]),
        users,
      ]
    }
    nonisolated static var actions: [JSONValue] {
      TrendFeedbackKind.allCases.map {
        .object([
          "key": .string($0.rawValue),
          "value": .object([
            "feedbackType": .string("SeeFewer"),
            "feedbackUrl": .string("/2/guide/insert_feedback/" + $0.rawValue + ".json"),
            "prompt": .string("SYNTHETIC " + $0.rawValue),
            "confirmation": .string("SYNTHETIC hidden"), "hasUndoAction": .bool(false),
          ]),
        ])
      }
    }
    nonisolated static var users: JSONValue {
      .object([
        "entryId": .string("SYNTHETIC-users"), "sortIndex": .string("99999996"),
        "content": .object([
          "entryType": .string("TimelineTimelineModule"),
          "header": .object(["text": .string("Who to follow")]),
          "footer": .object(["landingUrl": .object(["url": .string("twitter://connect_people")])]),
          "items": .array([
            .object([
              "entryId": .string("SYNTHETIC-user-child"),
              "item": .object([
                "itemContent": .object([
                  "itemType": .string("TimelineUser"),
                  "user_results": .object([
                    "result": .object([
                      "__typename": .string("User"), "rest_id": .string("900001"),
                      "core": .object([
                        "name": .string("SYNTHETIC recommendation"),
                        "screen_name": .string("roost_synthetic"),
                      ]), "relationship_perspectives": .object(["following": .bool(false)]),
                    ])
                  ]),
                ])
              ]),
            ])
          ]),
        ]),
      ])
    }
  }

  actor SyntheticTrendFeedback: TrendFeedbackServing {
    nonisolated let available = true
    let store: TimelineStore
    let mode: String
    var values: [UUID: TrendFeedbackState] = [:]
    init(store: TimelineStore, mode: String) {
      self.store = store
      self.mode = mode
    }
    func retain(_ owners: Set<AccountRef>) {
      values = values.filter { owners.contains($0.value.owner) }
    }
    func prepare(_ position: FeedbackPosition) async -> TrendFeedbackState? {
      guard let snapshot = try? await store.snapshot(position.binding),
        snapshot.state.generation == position.generation,
        let entry = snapshot.state.entries.first(where: { $0.id.entryID == position.entryID }),
        case .item(.trend(let trend)) = entry.content, let menu = trend.feedback
      else { return nil }
      if let old = values.values.first(where: {
        $0.owner == position.binding.account && $0.identity == trend.identity
      }) {
        return old
      }
      let value = TrendFeedbackState(
        owner: position.binding.account, identity: trend.identity, position: position, menu: menu)
      values[value.id] = value
      return value
    }
    func submit(_ id: UUID, key: String, owner: AccountRef) -> TrendFeedbackState? {
      change(id, key: key, undo: false, owner: owner)
    }
    func undo(_ id: UUID, owner: AccountRef) -> TrendFeedbackState? {
      change(id, key: nil, undo: true, owner: owner)
    }
    func retry(_ id: UUID, owner: AccountRef) -> TrendFeedbackState? {
      guard var value = values[id], value.owner == owner, value.result?.outcome == .unknown else {
        return nil
      }
      value.result = .init(outcome: .confirmed(.ack), dispatched: true, value: !value.undoing)
      value.hidden = !value.undoing
      value.retired = value.undoing
      values[id] = value
      return value
    }
    private func change(_ id: UUID, key: String?, undo: Bool, owner: AccountRef)
      -> TrendFeedbackState?
    {
      guard var value = values[id], value.owner == owner, !value.retired else { return nil }
      if value.result?.outcome == .unknown { return value }
      if undo {
        guard value.hidden, value.selectedKey != nil else { return value }
      } else {
        guard !value.hidden, value.menu.choices.contains(where: { $0.id == key }) else {
          return value
        }
        value.selectedKey = key
      }
      value.undoing = undo
      if mode == "unknown" {
        value.result = .init(outcome: .unknown, dispatched: true)
      } else if mode == "refusal" {
        value.result = .init(outcome: .refused([186]), dispatched: true)
      } else {
        value.hidden = !undo
        value.retired = undo
        value.restored = undo ? true : nil
        value.result = .init(outcome: .confirmed(.ack), dispatched: true, value: !undo)
      }
      values[id] = value
      return value
    }
  }
#endif
