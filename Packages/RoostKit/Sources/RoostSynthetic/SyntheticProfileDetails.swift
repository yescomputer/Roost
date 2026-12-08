#if DEBUG
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostLive
  import RoostPlatform
  import RoostProtocol

  actor SyntheticProfileDetails: ProfileDetailsReading, ProfileRelationshipChanging {
    let service: AccountService
    let writes: SyntheticWrites
    let mode: String
    private var settings: [AccountRef: [UserIdentity: Bool]] = [:]
    private var blocked: Set<FollowTarget> = []
    init(service: AccountService, writes: SyntheticWrites, mode: String) {
      self.service = service
      self.writes = writes
      self.mode = mode
    }
    func relationship(_ target: UserIdentity, owner: AccountRef, fresh: Bool) async throws
      -> ProfileRelationshipRead
    {
      let lease = try await service.beginRequest(owner: owner, scope: .page)
      do {
        if mode == "error" { throw URLError(.notConnectedToInternet) }
        try await service.validateRequest(lease)
        let value = ProfileRelationship(
          source: UserIdentity(userID: owner.id.userID), target: target,
          following: mode == "missing"
            ? nil
            : mode == "not-followed"
              ? false
              : writes.following(
                target, owner: owner,
                initial: ["followed", "off", "unknown", "refusal"].contains(mode)),
          wantRetweets: mode == "missing" ? nil : settings[owner]?[target] ?? (mode != "off"))
        if fresh { blocked.remove(FollowTarget(owner: owner, user: target)) }
        let observation = try service.observations.begin(owner)
        await service.finishRequest(lease)
        return ProfileRelationshipRead(value: value, observation: observation)
      } catch {
        await service.finishRequest(lease)
        throw error
      }
    }
    func changeReposts(_ enabled: Bool, target: UserIdentity, owner: AccountRef) async
      -> PostActionResult<ProfileRelationshipRead>
    {
      let key = FollowTarget(owner: owner, user: target)
      if blocked.contains(key) { return .init(outcome: .unknown, dispatched: true) }
      do {
        let before = try await relationship(target, owner: owner, fresh: true)
        guard before.value.following == true, before.value.wantRetweets != nil,
          target.userID != owner.id.userID
        else { return .init(outcome: .notSent(.unavailable), dispatched: false) }
        if mode == "unknown" {
          blocked.insert(key)
          return .init(outcome: .unknown, dispatched: true)
        }
        if mode == "refusal" { return .init(outcome: .refused([186]), dispatched: true) }
        settings[owner, default: [:]][target] = enabled
        let after = try await relationship(target, owner: owner, fresh: true)
        return .init(
          outcome: .confirmed(.readBack), dispatched: true, value: after,
          observation: after.observation)
      } catch { return .init(outcome: .notSent(.unavailable), dispatched: false) }
    }
    func about(_ target: UserIdentity, username: String, owner: AccountRef) async throws
      -> AccountAbout
    {
      let lease = try await service.beginRequest(owner: owner, scope: .page)
      do {
        if mode == "error" { throw URLError(.notConnectedToInternet) }
        let fields: [String: JSONValue] =
          mode == "missing" || mode == "empty"
          ? [:]
          : [
            "account_based_in": .string("Synthetic region"), "source": .string("Web"),
            "username_changes": .object(["count": .string("0")]),
          ]
        let result = try AccountAbout.decode(
          .object([
            "user_result_by_screen_name": .object([
              "result": .object([
                "__typename": .string("User"), "rest_id": .string(target.userID),
                "core": .object(["screen_name": .string(username)]),
                "about_profile": .object(fields),
              ])
            ])
          ]), user: target, username: username)
        try await service.validateRequest(lease)
        await service.finishRequest(lease)
        return result
      } catch {
        await service.finishRequest(lease)
        throw error
      }
    }
    func followingContext(_ target: UserIdentity, cursor: String?, owner: AccountRef) async throws
      -> FollowingContextPage
    {
      let lease = try await service.beginRequest(owner: owner, scope: .page)
      do {
        if mode == "error" { throw URLError(.notConnectedToInternet) }
        let rows: [JSONValue] =
          mode == "empty"
          ? []
          : [
            .object([
              "id_str": .string(target.userID == "900001" ? "900002" : "900001"),
              "screen_name": .string(
                target.userID == "900001" ? "roost_reader" : "roost_synthetic"),
              "name": .string(target.userID == "900001" ? "Synthetic Reader" : "Synthetic Author"),
            ])
          ]
        var fields: [String: JSONValue] = ["users": .array(rows), "next_cursor_str": .string("0")]
        if mode != "missing" { fields["total_count"] = .integer(mode == "empty" ? 0 : 7) }
        let result = try FollowingContextPage.decode(.object(fields), owner: owner, target: target)
        try await service.validateRequest(lease)
        await service.finishRequest(lease)
        return result
      } catch {
        await service.finishRequest(lease)
        throw error
      }
    }
  }
#endif
