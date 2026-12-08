import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol

public enum NotificationSettingWriteError: Error, Sendable { case unconfirmed }
public actor LiveNotificationSettings: NotificationSettingsChanging {
  let reader: LiveNotificationFilterReads
  private enum Group: Hashable, Sendable { case quality, advanced }
  private struct Key: Hashable, Sendable {
    let owner: AccountRef
    let group: Group
  }
  private enum Value: Sendable, Equatable {
    case quality(Bool)
    case advanced(AdvancedNotificationFilters)
  }
  private let mutations = GuardedMutationExecutor<Key, Value>()
  public init(context: LiveRequestContext) {
    reader = LiveNotificationFilterReads(context: context)
  }
  public func quality(owner: AccountRef, fresh: Bool = true) async throws -> NotificationFilterRead<
    Bool
  > {
    let result = try await read(.quality, owner: owner, fresh: fresh)
    guard case .quality(let value) = result.value else { throw NotificationFilterError.incomplete }
    return .init(value: value, observation: result.observation)
  }
  public func advanced(owner: AccountRef, fresh: Bool = true) async throws
    -> NotificationFilterRead<AdvancedNotificationFilters>
  {
    let result = try await read(.advanced, owner: owner, fresh: fresh)
    guard case .advanced(let value) = result.value else { throw NotificationFilterError.incomplete }
    return .init(value: value, observation: result.observation)
  }
  public func joined(owner: AccountRef) async throws -> [JoinedCommunity] {
    try await reader.joined(owner: owner).value
  }
  public func community(_ id: String, owner: AccountRef) async throws
    -> CommunityNotificationSettings
  {
    try await reader.community(id, owner: owner).value
  }
  public func changeQuality(_ value: Bool, owner: AccountRef) async -> PostActionResult<Bool> {
    let result = await change(.quality, field: nil, to: value, owner: owner)
    let current: Bool? = if case .quality(let value) = result.value { value } else { nil }
    return .init(
      attempt: result.attempt, outcome: result.outcome, dispatched: result.dispatched,
      value: current, observation: result.observation)
  }
  public func changeAdvanced(_ field: AdvancedNotificationFilter, value: Bool, owner: AccountRef)
    async -> PostActionResult<AdvancedNotificationFilters>
  {
    let result = await change(.advanced, field: field, to: value, owner: owner)
    let current: AdvancedNotificationFilters? =
      if case .advanced(let value) = result.value { value } else { nil }
    return .init(
      attempt: result.attempt, outcome: result.outcome, dispatched: result.dispatched,
      value: current, observation: result.observation)
  }
  private func read(_ group: Group, owner: AccountRef, fresh: Bool) async throws
    -> NotificationFilterRead<Value>
  {
    let result: NotificationFilterRead<Value>
    switch group {
    case .quality:
      let read = try await reader.quality(owner: owner, fresh: fresh)
      result = .init(value: .quality(read.value), observation: read.observation)
    case .advanced:
      let read = try await reader.advanced(owner: owner, fresh: fresh)
      result = .init(value: .advanced(read.value), observation: read.observation)
    }
    let key = Key(owner: owner, group: group)
    if fresh {
      mutations.clearUnknownBarrierIfNewer(key: key, observation: result.observation)
    }
    return result
  }
  private func change(
    _ group: Group, field: AdvancedNotificationFilter?, to value: Bool, owner: AccountRef
  ) async -> PostActionResult<Value> {
    let key = Key(owner: owner, group: group)
    return await mutations.execute(
      key: key, owner: owner, observations: reader.sender.observations,
      requireObservationFence: true
    ) { dispatch in
      var acknowledged = false
      var captured: SessionRequest?
      do {
        guard await reader.sender.service.browserProfile(for: owner) != nil else {
          throw NotificationFilterError.unavailable
        }
        let lease = try await reader.sender.service.beginRequest(owner: owner, scope: .background)
        captured = lease
        let profile: EndpointID
        let values: [String: JSONValue]
        switch group {
        case .quality:
          profile = .xRest01Web4
          values = [QualityFilterSetting.formField: .string(QualityFilterSetting.formValue(value))]
        case .advanced:
          guard let field else { throw NotificationFilterError.malformed }
          profile = .xRest23Web2
          values = AdvancedNotificationFilters.form(field, to: value).mapValues(JSONValue.string)
        }
        try await reader.sender.service.validateRequest(lease)
        let ack = try await reader.sender.sendFormWriteObserved(
          profile,
          values: values, owner: owner, lease: lease, dispatched: { dispatch.mark() },
          decode: { data in
            switch group {
            case .quality:
              let parsed = try QualityFilterSetting.parse(data)
              guard parsed == value else { throw NotificationFilterError.incomplete }
              return Value.quality(parsed)
            case .advanced:
              guard let field else { throw NotificationFilterError.malformed }
              let parsed = try AdvancedNotificationFilters.decode(data)
              guard parsed.values[field.rawValue] == value else {
                throw NotificationFilterError.incomplete
              }
              return Value.advanced(parsed)
            }
          })
        acknowledged = true
        try await reader.sender.service.validateRequest(lease)
        try Task.checkCancellation()
        await reader.sender.service.finishRequest(lease)
        return .init(
          outcome: .confirmed(.ack), dispatched: true,
          value: ack.value, observation: ack.observation)
      } catch {
        var valid = true
        if let captured {
          do { try await reader.sender.service.validateRequest(captured) } catch { valid = false }
          await reader.sender.service.finishRequest(captured)
        }
        return dispatch.failure(
          valid ? error : OwnershipError.superseded,
          acknowledged: acknowledged)
      }
    }
  }
}
