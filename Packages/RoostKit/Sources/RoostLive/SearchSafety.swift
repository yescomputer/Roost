import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol

public actor LiveSearchSafety: SearchSafetyChanging {
  private let mutations = GuardedMutationExecutor<AccountRef, SearchSafetyRead>()
  private var latest: [AccountRef: (value: SearchSafety, observation: RequestObservation?)] = [:]
  let sender: LiveRequestSender
  public init(context: LiveRequestContext) { sender = context.sender }
  private func recordLatest(
    _ value: SearchSafety, observation: RequestObservation?, for owner: AccountRef
  ) {
    if let existing = latest[owner]?.observation {
      guard let observation, observation.owner == existing.owner,
        observation.clock == existing.clock, observation.sequence > existing.sequence
      else { return }
    }
    latest[owner] = (value, observation)
  }
  public func read(owner: AccountRef, fresh: Bool = false) async throws -> SearchSafetyRead {
    guard let browser = await sender.service.browserProfile(for: owner),
      let record = EndpointRegistry.bundled.reviewed(.rweb078Web1)
    else { throw PostManagementError.unavailable }
    let url = try record.viewerURL(owner.id.userID)
    let profile = try ReviewedTypeaheadCatalog.make(record, url: url, browser: browser)
    let result = try await sender.send(
      profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs,
      owner: owner, browser: browser, readNotBefore: fresh ? .now : nil,
      challengePolicy: .stopWithoutReplay,
      record: { failure, status in
        self.sender.recordSettings(
          contractID: record.contractID, action: "search-safety-read", failure: failure,
          status: status)
      }, build: { URLRequest(url: url) },
      decode: { envelope in
        guard envelope.error.transportStatus == 200, envelope.error.serviceErrors.isEmpty,
          envelope.error.decodeIssues.isEmpty, let data = envelope.data
        else { throw RequestFailure.envelope(envelope.error) }
        return SearchSafetyRead(
          value: try SearchSafety.decode(data), observation: envelope.observation)
      })
    recordLatest(result.value, observation: result.observation, for: owner)
    if fresh {
      mutations.clearUnknownBarrierIfNewer(key: owner, observation: result.observation)
    }
    return result
  }
  public func change(_ setting: SearchSafetySetting, enabled: Bool, owner: AccountRef) async
    -> PostActionResult<SearchSafetyRead>
  {
    await mutations.execute(key: owner, owner: owner, observations: sender.observations) {
      dispatch in
      var captured: SessionRequest?
      var acknowledged = false
      do {
        guard let browser = await sender.service.browserProfile(for: owner),
          let record = EndpointRegistry.bundled.reviewed(.rweb080Web1)
        else { throw PostManagementError.unavailable }
        let lease = try await sender.service.beginRequest(owner: owner, scope: .background)
        captured = lease
        let before: SearchSafety
        if let cached = latest[owner]?.value {
          before = cached
        } else {
          before = try await read(owner: owner, fresh: true).value
        }
        let desired = before.changing(setting, enabled: enabled)
        try await sender.service.validateRequest(lease)
        let url = try record.viewerURL(owner.id.userID)
        let endpoint = try record.writeEndpoint(
          url: url, browser: browser, graphQL: false,
          maximumBytes: 1024 * 1024, timeout: "search-safety-change", response: .empty)
        let body = try JSONEncoder().encode(desired)
        let observation = try await sender.send(
          endpoint, bearer: .webClient, transactionIDs: true,
          owner: owner, browser: browser, scope: .background,
          challengePolicy: .stopWithoutReplay,
          beforeSend: { try await self.sender.service.validateRequest(lease) },
          wasDispatched: { dispatch.mark() },
          record: { failure, status in
            self.sender.recordSettings(
              contractID: "RWEB-080", action: "search-safety-write", failure: failure,
              status: status)
          }, build: { .post(url, body: body, contentType: "application/json") },
          decode: { envelope in
            guard envelope.error.transportStatus == 200, envelope.error.serviceErrors.isEmpty,
              envelope.error.decodeIssues.isEmpty, envelope.error.transportFailure == nil,
              envelope.body.isEmpty, envelope.data == nil
            else { throw PostActionDecodeError.incomplete }
            return envelope.observation
          })
        acknowledged = true
        try await sender.service.validateRequest(lease)
        try Task.checkCancellation()
        recordLatest(desired, observation: observation, for: owner)
        await sender.service.finishRequest(lease)
        let confirmed = SearchSafetyRead(value: desired, observation: observation)
        return .init(
          outcome: .confirmed(.ack), dispatched: true, value: confirmed,
          observation: observation)
      } catch {
        var valid = true
        if let captured {
          do { try await sender.service.validateRequest(captured) } catch { valid = false }
          await sender.service.finishRequest(captured)
        }
        let result: PostActionResult<SearchSafetyRead> = dispatch.failure(
          valid ? error : OwnershipError.superseded,
          acknowledged: acknowledged)
        if result.outcome == .unknown { latest[owner] = nil }
        return result
      }
    }
  }
}
