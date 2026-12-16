#if DEBUG
  public import RoostPlatform
  public import Foundation
  public import RoostDomain
  public import RoostIdentity
  import RoostProtocol
  import RoostNetworking

  /// Debug fixture server only. Its file stores synthetic identities, never credentials, and
  /// lets UI flows distinguish cache replay from a fresh server read across a cold launch.
  public actor SyntheticListManagement: ListManaging {
    private struct Value: Codable {
      var details: ListDetails
      let owner: String
      var members: Set<String>
      var deleted = false
    }
    private let service: AccountService
    private let file: URL
    private var values: [AccountID: [String: Value]]
    private var throttleNextUpdate: Bool
    public init(service: AccountService, root: URL, throttleFirstUpdate: Bool = false) throws {
      throttleNextUpdate = throttleFirstUpdate
      self.service = service
      file = root.appendingPathComponent("synthetic-list-server.json")
      if FileManager.default.fileExists(atPath: file.path) {
        let data = try Data(contentsOf: file)
        guard data.count <= 1024 * 1024 else { throw ListManagementError.corruptJournal }
        values = try JSONDecoder().decode([AccountID: [String: Value]].self, from: data)
      } else {
        values = [:]
      }
    }
    private func authorize(_ owner: AccountRef) async throws {
      let request = try await service.beginRequest(owner: owner)
      do { try await service.validateRequest(request) } catch {
        await service.finishRequest(request)
        throw error
      }
      await service.finishRequest(request)
    }
    private func collection(_ account: AccountID) -> [String: Value] {
      values[account] ?? [
        "700001": Value(
          details: ListDetails(
            name: "Synthetic List", description: "A local test list.", isPrivate: false),
          owner: "900001", members: ["900001", "900002", "100001"]),
        "700002": Value(
          details: ListDetails(name: "Private Synthetic List", description: "", isPrivate: true),
          owner: "100001", members: ["900002"]),
      ]
    }
    private func value(_ list: String, account: AccountID) throws -> Value {
      guard let value = collection(account)[list], !value.deleted else {
        throw ListManagementError.unconfirmed
      }
      return value
    }
    private func summary(_ list: String, _ value: Value) -> ListSummary {
      ListSummary(
        id: list, name: value.details.name, description: value.details.description,
        isPrivate: value.details.isPrivate, memberCount: value.members.count,
        ownerUsername: SyntheticTimelines.postingUser(value.owner).username,
        subscriberCount: list == "700001" ? 1234 : 0, following: list == "700001",
        ownerID: value.owner)
    }
    private func save(_ value: Value, list: String, account: AccountID) throws {
      var set = collection(account)
      set[list] = value
      var next = values
      next[account] = set
      let data = try JSONEncoder().encode(next)
      guard data.count <= 1024 * 1024 else { throw ListManagementError.unavailable }
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: file, options: .atomic)
      values = next
    }
    public func read(_ list: String, owner: AccountRef) async throws -> ListSummary {
      try await authorize(owner)
      return summary(list, try value(list, account: owner.id))
    }
    public func create(_ details: ListDetails, owner: AccountRef) async throws -> ListSummary {
      try await authorize(owner)
      guard details.isValid else { throw ListManagementError.invalidFields }
      let id = "synthetic-" + UUID().uuidString
      let value = Value(details: details, owner: owner.id.userID, members: [])
      try save(value, list: id, account: owner.id)
      return summary(id, value)
    }
    public func resumeCreation(owner: AccountRef) async throws -> ListSummary? {
      try await authorize(owner)
      return nil
    }
    public func recoverCreation(_ list: String, owner: AccountRef) async throws -> ListSummary {
      throw ListManagementError.unconfirmed
    }
    public func update(_ list: String, details: ListDetails, owner: AccountRef) async throws
      -> ListSummary
    {
      try await authorize(owner)
      guard details.isValid else { throw ListManagementError.invalidFields }
      var value = try value(list, account: owner.id)
      guard value.owner == owner.id.userID else { throw ListManagementError.notOwner }
      if throttleNextUpdate {
        throttleNextUpdate = false
        throw RequestFailure.scheduling(.localThrottle(retryAfter: .seconds(15)))
      }
      value.details = details
      try save(value, list: list, account: owner.id)
      return summary(list, value)
    }
    public func delete(_ list: String, owner: AccountRef) async throws {
      try await authorize(owner)
      var value = try value(list, account: owner.id)
      guard value.owner == owner.id.userID else { throw ListManagementError.notOwner }
      value.deleted = true
      try save(value, list: list, account: owner.id)
    }
    public func resumeDeletion(_ list: String, owner: AccountRef) async throws -> Bool {
      try await authorize(owner)
      return collection(owner.id)[list]?.deleted == true
    }
    public func setMember(_ desired: Bool, user: UserIdentity, list: String, owner: AccountRef)
      async throws -> ListSummary
    {
      try await authorize(owner)
      var value = try value(list, account: owner.id)
      guard value.owner == owner.id.userID else { throw ListManagementError.notOwner }
      if desired { value.members.insert(user.userID) } else { value.members.remove(user.userID) }
      try save(value, list: list, account: owner.id)
      return summary(list, value)
    }
    func page(query: QueryIdentity, direction: LoadDirection) -> SyntheticTimelines.Page? {
      let set = collection(query.account)
      func listJSON(_ id: String, _ value: Value) -> JSONValue {
        .object([
          "id_str": .string(id), "name": .string(value.details.name),
          "description": .string(value.details.description),
          "mode": .string(value.details.isPrivate ? "Private" : "Public"),
          "member_count": .integer(Int64(value.members.count)),
          "subscriber_count": .integer(id == "700001" ? 1234 : 0),
          "following": .bool(id == "700001"),
          "user_results": .object([
            "result": .object([
              "__typename": .string("User"), "rest_id": .string(value.owner),
              "core": .object([
                "screen_name": .string(
                  SyntheticTimelines.postingUser(value.owner).username)
              ]),
            ])
          ]),
        ])
      }
      func wrap(_ timeline: JSONValue) -> JSONValue {
        .object(["synthetic": .object(["timeline": timeline])])
      }
      func timeline(_ entries: [JSONValue], terminalCursors: Bool = false) -> JSONValue {
        if terminalCursors {
          let cursors: [JSONValue] = ["Top", "Bottom"].map { position in
            .object([
              "entryId": .string("SYNTHETIC-cursor-" + position), "sortIndex": .string("0"),
              "content": .object([
                "entryType": .string("TimelineTimelineCursor"),
                "cursorType": .string(position), "value": .string("SYNTHETIC-" + position),
              ]),
            ])
          }
          return wrap(
            .object([
              "instructions": .array([
                .object(["type": .string("TimelineClearCache")]),
                .object([
                  "type": .string("TimelineTerminateTimeline"), "direction": .string("Top"),
                ]),
                .object([
                  "type": .string("TimelineTerminateTimeline"), "direction": .string("Bottom"),
                ]),
                .object([
                  "type": .string("TimelineAddEntries"), "entries": .array(entries + cursors),
                ]),
              ])
            ]))
        }
        return
          wrap(
            .object([
              "instructions": .array(
                (direction == .refresh ? [.object(["type": .string("TimelineClearCache")])] : [])
                  + [
                    .object(["type": .string("TimelineAddEntries"), "entries": .array(entries)]),
                    .object([
                      "type": .string("TimelineTerminateTimeline"), "direction": .string("Bottom"),
                    ]),
                  ])
            ]))
      }
      func person(_ id: String, sort: Int) -> JSONValue {
        let known = SyntheticTimelines.person(id)
        return .object([
          "entryId": .string("synthetic-person-" + id), "sortIndex": .string(String(sort)),
          "content": .object([
            "entryType": .string("TimelineTimelineItem"),
            "itemContent": .object([
              "itemType": .string("TimelineUser"),
              "user_results": .object([
                "result": .object([
                  "__typename": .string("User"), "rest_id": .string(id),
                  "core": .object([
                    "name": .string(known?.name ?? "Synthetic Person"),
                    "screen_name": .string(known?.username ?? "synthetic_" + id),
                  ]),
                ])
              ]),
            ]),
          ]),
        ])
      }
      if query.timeline == .lists || (query.timeline == .search && query.child == "list") {
        let entries = set.sorted { $0.key < $1.key }.filter { !$0.value.deleted }.enumerated().map {
          i, pair in
          JSONValue.object([
            "entryId": .string("list-" + pair.key), "sortIndex": .string(String(100 - i)),
            "content": .object([
              "entryType": .string("TimelineTimelineItem"),
              "itemContent": .object([
                "itemType": .string("TimelineTwitterList"), "list": listJSON(pair.key, pair.value),
              ]),
            ]),
          ])
        }
        return SyntheticTimelines.Page(
          shape: .urt, payload: timeline(direction == .refresh ? entries : []))
      }
      if query.timeline == .list, let list = query.owner, let value = set[list] {
        var page =
          ["700001", "700002"].contains(list)
          ? (SyntheticTimelines.page(for: query, direction: direction)
            ?? SyntheticTimelines.Page(shape: .urt, payload: timeline([])))
          : SyntheticTimelines.Page(shape: .urt, payload: timeline([]))
        if value.deleted { return SyntheticTimelines.Page(shape: .urt, payload: timeline([])) }
        page.header = wrap(listJSON(list, value))
        return page
      }
      if query.timeline == .listMembers, let list = query.owner, let value = set[list],
        !value.deleted
      {
        return SyntheticTimelines.Page(
          shape: .listMembers,
          payload: timeline(
            direction == .refresh
              ? value.members.sorted().enumerated().map { person($1, sort: 100 - $0) } : [],
            terminalCursors: true))
      }
      // Add/remove from Lists: the account's own lists, flagged with the asked user.
      if query.timeline == .userLists, query.child == "ownerships", let target = query.owner,
        target != query.account.userID
      {
        let entries = set.sorted { $0.key < $1.key }.filter {
          !$0.value.deleted && $0.value.owner == query.account.userID
        }.enumerated().map { i, pair in
          var list = listJSON(pair.key, pair.value).objectValue ?? [:]
          list["is_member"] = .bool(pair.value.members.contains(target))
          return JSONValue.object([
            "entryId": .string("list-" + pair.key), "sortIndex": .string(String(100 - i)),
            "content": .object([
              "entryType": .string("TimelineTimelineItem"),
              "itemContent": .object([
                "itemType": .string("TimelineTwitterList"), "list": .object(list),
              ]),
            ]),
          ])
        }
        return SyntheticTimelines.Page(
          shape: .scopedDirectory, payload: timeline(direction == .refresh ? entries : []))
      }
      if query.timeline == .listSuggestions, let list = query.owner, let value = set[list],
        !value.deleted, value.owner == query.account.userID
      {
        let ids = ["900001", "200001"].filter { !value.members.contains($0) }
        return SyntheticTimelines.Page(
          shape: .scopedDirectory,
          payload: timeline(
            direction == .refresh ? ids.enumerated().map { person($1, sort: 100 - $0) } : []))
      }
      if query.timeline == .search, query.child == "user" {
        let ids = ["900002", "200001"].filter { _ in
          query.filter.isEmpty || "Synthetic Reader Person".localizedStandardContains(query.filter)
        }
        return SyntheticTimelines.Page(
          shape: .urt,
          payload: timeline(
            direction == .refresh ? ids.enumerated().map { person($1, sort: 100 - $0) } : []))
      }
      return nil
    }
  }
#endif
