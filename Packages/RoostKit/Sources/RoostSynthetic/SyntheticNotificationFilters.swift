#if DEBUG
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostLive
  import RoostPlatform
  import RoostProtocol

  actor SyntheticNotificationFilters: MutedKeywordManaging, NotificationSettingsChanging {
    let service: AccountService
    let mode: String
    var words: [AccountRef: [MutedKeyword]] = [:]
    var receipts: [AccountRef: MutedKeywordReceipt] = [:]
    var retired: [AccountID: Set<String>] = [:]
    var qualityValues: [AccountRef: Bool] = [:]
    var advancedValues: [AccountRef: AdvancedNotificationFilters] = [:]
    var checked: Set<AccountRef> = []
    init(service: AccountService, mode: String) {
      self.service = service
      self.mode = mode
    }
    func read(owner: AccountRef, fresh: Bool) async throws -> NotificationFilterRead<[MutedKeyword]>
    {
      try await validate(owner)
      if mode == "unknown-read-error", receipts[owner] != nil {
        throw NotificationFilterError.unavailable
      }
      if mode == "expiry", words[owner] == nil {
        words[owner] = try MutedKeyword.list(
          .object([
            "muted_keywords": .array([
              expiryWord("permanent", until: .null),
              expiryWord("future", until: .string("4086590400000")),
              expiryWord("expired", until: .string("962452800000")),
              expiryWord("unknown-expiry", until: nil),
            ])
          ]))
      }
      checked.insert(owner)
      return .init(value: words[owner] ?? [], observation: try service.observations.begin(owner))
    }
    func discouraged(owner: AccountRef) async throws -> [String] {
      try await validate(owner)
      return ["the", "and"]
    }
    func pending(owner: AccountRef) async throws -> MutedKeywordReceipt? {
      try await validate(owner)
      return receipts[owner]
    }
    func retiredIDs(owner: AccountRef) async throws -> Set<String> {
      try await validate(owner)
      return retired[owner.id] ?? []
    }
    func needsReview(owner: AccountRef) async throws -> Bool {
      try await validate(owner)
      return mode == "capacity"
    }
    func resolve(candidateID: String?, owner: AccountRef) async throws {
      try await validate(owner)
      guard checked.contains(owner), let receipt = receipts[owner] else {
        throw NotificationFilterError.pending
      }
      let current = words[owner] ?? []
      guard !receipt.hasIdentityConflict(in: current, retiredIDs: retired[owner.id] ?? []) else {
        throw NotificationFilterError.conflict
      }
      let same = current.filter { $0.keyword == receipt.intent.keyword }
      if let candidateID {
        guard same.count == 1, same.first?.id == candidateID,
          receipt.adoptionCandidate(in: current, retiredIDs: retired[owner.id] ?? [])?.id
            == candidateID
            || receipt.currentXCandidate(in: current, retiredIDs: retired[owner.id] ?? [])?.id
              == candidateID
        else { throw NotificationFilterError.conflict }
      } else if !same.isEmpty || receipt.operation != .create {
        throw NotificationFilterError.conflict
      }
      if let old = receipt.oldID, receipt.operation == .update, old != candidateID {
        retired[owner.id, default: []].insert(old)
      }
      receipts[owner] = nil
    }
    func change(
      _ operation: MutedKeywordOperation, intent: MutedKeywordIntent,
      target: MutedKeyword?, owner: AccountRef
    ) async -> PostActionResult<[MutedKeyword]> {
      do {
        try await validate(owner)
        try intent.validate()
        if operation == .create, intent.duration == nil { throw NotificationFilterError.malformed }
        if let target, retired[owner.id]?.contains(target.id) == true {
          throw NotificationFilterError.staleIdentity
        }
        if let pending = receipts[owner] {
          return .init(attempt: pending.id, outcome: .unknown, dispatched: true)
        }
        if operation == .update, intent.duration == nil, let target,
          words[owner]?.contains(target) == true, intent.matches(target, previous: target)
        {
          return .init(
            outcome: .confirmed(.readBack), dispatched: false, value: words[owner],
            observation: try service.observations.begin(owner))
        }
        if mode == "refusal" { return .init(outcome: .refused([186]), dispatched: true) }
        let id = "SYNTHETIC-word-" + UUID().uuidString
        var next = words[owner] ?? []
        let original = next
        if let target { next.removeAll { $0.id == target.id } }
        let differingUpdate =
          operation == .update && ["update-current", "update-conflict"].contains(mode)
        if operation != .destroy {
          let now = Int64(Date().timeIntervalSince1970 * 1000)
          let until: Int64?
          if let duration = intent.duration {
            until = duration.milliseconds.map { (target?.validUntil ?? now) + $0 }
          } else {
            until = target?.validUntil
          }
          let object: JSONValue = .object([
            "id": .string(id), "keyword": .string(intent.keyword),
            "mute_surfaces": .array(intent.wireSurfaces.map(JSONValue.string)),
            "mute_options": .array(intent.wireOptions.map(JSONValue.string)),
            "created_at": .string(String(now)), "valid_from": .null,
            "valid_until": differingUpdate
              ? .null : until.map { .string(String($0)) } ?? .null,
          ])
          next.append(
            contentsOf: try MutedKeyword.list(.object(["muted_keywords": .array([object])])))
        }
        if mode == "update-conflict", differingUpdate { next += original }
        if operation == .update, !differingUpdate,
          !["unknown", "unknown-read-error"].contains(mode), let target
        {
          retired[owner.id, default: []].insert(target.id)
        }
        words[owner] = next
        if ["unknown", "unknown-read-error"].contains(mode) || differingUpdate {
          var receipt = MutedKeywordReceipt(
            owner: owner.id, operation: operation, intent: intent, oldID: target?.id,
            previous: target)
          receipt.phase = .unknown
          receipt.dispatched = true
          receipt.recoveryFence = DispatchFence(try service.observations.begin(owner))
          receipts[owner] = receipt
          checked.remove(owner)
          return .init(attempt: receipt.id, outcome: .unknown, dispatched: true)
        }
        return .init(
          outcome: .confirmed(.readBack), dispatched: true, value: next,
          observation: try service.observations.begin(owner))
      } catch { return .init(outcome: .notSent(.unavailable), dispatched: false) }
    }
    func quality(owner: AccountRef, fresh: Bool) async throws -> NotificationFilterRead<Bool> {
      try await validate(owner)
      return .init(
        value: qualityValues[owner] ?? true, observation: try service.observations.begin(owner))
    }
    func advanced(owner: AccountRef, fresh: Bool) async throws -> NotificationFilterRead<
      AdvancedNotificationFilters
    > {
      try await validate(owner)
      let value =
        try advancedValues[owner]
        ?? AdvancedNotificationFilters(
          values:
            Dictionary(
              uniqueKeysWithValues: AdvancedNotificationFilter.allCases.map { ($0.rawValue, false) }
            ))
      return .init(value: value, observation: try service.observations.begin(owner))
    }
    func changeQuality(_ value: Bool, owner: AccountRef) async -> PostActionResult<Bool> {
      do {
        try await validate(owner)
        if mode == "unknown" { return .init(outcome: .unknown, dispatched: true) }
        if mode == "refusal" { return .init(outcome: .refused([186]), dispatched: true) }
        qualityValues[owner] = value
        return .init(
          outcome: .confirmed(.ack), dispatched: true, value: value,
          observation: try service.observations.begin(owner))
      } catch { return .init(outcome: .notSent(.unavailable), dispatched: false) }
    }
    func changeAdvanced(_ field: AdvancedNotificationFilter, value: Bool, owner: AccountRef) async
      -> PostActionResult<AdvancedNotificationFilters>
    {
      do {
        let before = try await advanced(owner: owner, fresh: true)
        if mode == "unknown" { return .init(outcome: .unknown, dispatched: true) }
        if mode == "refusal" { return .init(outcome: .refused([186]), dispatched: true) }
        let next = before.value.changing(field, to: value)
        advancedValues[owner] = next
        return .init(
          outcome: .confirmed(.ack), dispatched: true, value: next,
          observation: try service.observations.begin(owner))
      } catch { return .init(outcome: .notSent(.unavailable), dispatched: false) }
    }
    func joined(owner: AccountRef) async throws -> [JoinedCommunity] {
      try await validate(owner)
      if mode == "nonmember" { return [] }
      return try JoinedCommunity.inventory(
        .object([
          "viewer": .object([
            "user_results": .object([
              "result": .object([
                "community_memberships_slice": .object([
                  "slice_info": .object([:]),
                  "items_results": .array([
                    .object([
                      "result": .object([
                        "id_str": .string("SYNTHETIC-community"),
                        "name": .string("SwiftUI"),
                        "actions": .object([
                          "join_action_result": .object([
                            "reason": .string("ViewerIsMember")
                          ])
                        ]),
                      ])
                    ])
                  ]),
                ])
              ])
            ])
          ])
        ]))
    }
    func community(_ id: String, owner: AccountRef) async throws -> CommunityNotificationSettings {
      guard try await joined(owner: owner).contains(where: { $0.id == id }) else {
        throw NotificationFilterError.unavailable
      }
      return try CommunityNotificationSettings.decode(
        .object([
          "communityResults": .object([
            "result": .object([
              "id": .string(Data(("Community:" + id).utf8).base64EncodedString()),
              "notification_settings": .array([
                .object([
                  "notification_type": .string("PinnedTweet"),
                  "notification_setting": .string("Enabled"),
                ]),
                .object([
                  "notification_type": .string("SpaceStarted"),
                  "notification_setting": .string("Enabled"),
                ]),
              ]),
            ])
          ])
        ]))
    }
    private func validate(_ owner: AccountRef) async throws {
      try await service.validateImageAccess(owner)
      if mode == "read-error" { throw NotificationFilterError.unavailable }
    }
    private func expiryWord(_ id: String, until: JSONValue?) -> JSONValue {
      var fields: [String: JSONValue] = [
        "id": .string("SYNTHETIC-" + id), "keyword": .string("tamarisk " + id),
        "created_at": .string("915148800000"), "valid_from": .null,
        "mute_surfaces": .array([.string("home_timeline")]), "mute_options": .array([]),
      ]
      fields["valid_until"] = until
      return .object(fields)
    }
  }
#endif
