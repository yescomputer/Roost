import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol

/// The reviewed RWEB-012 partial error; both its code and complete path must match.
enum ListAppearanceServiceErrors {
  static let tolerated: Set<ToleratedServiceError> = [
    ToleratedServiceError(
      code: 214,
      path: ["list", "default_banner_media_results", "result"].map(ResponsePathComponent.field))
  ]
  static func accepts(_ error: ServiceError) -> Bool {
    tolerated.contains { $0.matches(error) }
  }
}
public actor LiveListAppearance: ListMuting {
  private struct Key: Hashable, Sendable {
    let owner: AccountRef
    let listID: String
  }
  private let mutations = GuardedMutationExecutor<Key, ListAppearanceRead>()
  let sender: LiveRequestSender
  public init(context: LiveRequestContext) { sender = context.sender }
  public func read(_ listID: String, owner: AccountRef, fresh: Bool = false) async throws
    -> ListAppearanceRead
  {
    guard !listID.isEmpty, listID.utf8.count <= 1024,
      let browser = await sender.service.browserProfile(for: owner),
      let profile = try ReviewedTimelineCatalog.profile(
        EndpointRegistry.bundled.reviewed(.rweb012Web1), browser: browser,
        shape: .listHeader, maximumRedirectHops: 0, maximumAttempts: 1,
        values: { _ in ["listId": .string(listID)] })
    else { throw PostManagementError.unavailable }
    let query = QueryIdentity(account: owner.id, timeline: .list, owner: listID)
    let payload = try profile.payload(
      TimelinePageRequest(query: query, direction: .refresh, cursor: nil))
    let result = try await sender.send(
      profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs,
      owner: owner, browser: browser, readNotBefore: fresh ? .now : nil,
      challengePolicy: .stopWithoutReplay,
      record: { failure, status in
        self.sender.recordSettings(
          contractID: "RWEB-012", action: "list-appearance-read", failure: failure, status: status)
      },
      build: { try .graphQL(profile.endpoint, payload: payload, headers: profile.requestHeaders) },
      decode: { envelope in
        guard envelope.error.transportStatus == 200, envelope.error.decodeIssues.isEmpty,
          envelope.error.serviceErrors.allSatisfy(ListAppearanceServiceErrors.accepts),
          let data = envelope.data
        else { throw RequestFailure.envelope(envelope.error) }
        return ListAppearanceRead(
          value: try ListAppearance.decode(data, owner: owner.id, listID: listID),
          observation: envelope.observation)
      })
    let key = Key(owner: owner, listID: listID)
    if fresh, result.value.muting != nil {
      mutations.clearUnknownBarrierIfNewer(key: key, observation: result.observation)
    }
    return result
  }
  public func changeMuting(_ enabled: Bool, listID: String, owner: AccountRef) async
    -> PostActionResult<ListAppearanceRead>
  {
    guard !listID.isEmpty, listID.utf8.count <= 1024 else {
      return .init(outcome: .notSent(.unavailable), dispatched: false)
    }
    let key = Key(owner: owner, listID: listID)
    return await mutations.execute(key: key, owner: owner, observations: sender.observations) {
      dispatch in
      var captured: SessionRequest?
      var acknowledged = false
      do {
        guard let browser = await sender.service.browserProfile(for: owner) else {
          throw PostManagementError.unavailable
        }
        let lease = try await sender.service.beginRequest(owner: owner, scope: .background)
        captured = lease
        // The list's loaded appearance offered this control; X's `"Done"` confirms it.
        let rid: EndpointID = enabled ? .rweb081Web1 : .rweb082Web1
        guard let record = EndpointRegistry.bundled.reviewed(rid), let url = record.baseURL
        else {
          throw PostManagementError.unavailable
        }
        let endpoint = try record.writeEndpoint(
          url: url, browser: browser, graphQL: true,
          maximumBytes: 1024 * 1024, timeout: "list-muting-change")
        let payload = try record.graphQLPayload(adding: ["listId": .string(listID)])
        try await sender.send(
          endpoint, bearer: .webClient, transactionIDs: true, owner: owner, browser: browser,
          scope: .background, challengePolicy: .stopWithoutReplay,
          beforeSend: { try await self.sender.service.validateRequest(lease) },
          wasDispatched: { dispatch.mark() },
          record: { failure, status in
            self.sender.recordSettings(
              contractID: record.contractID, action: "list-muting-write", failure: failure,
              status: status)
          }, build: { try .graphQL(endpoint, payload: payload, headers: record.contentTypeHeader) },
          decode: { envelope in
            guard envelope.error.transportStatus == 200, envelope.error.serviceErrors.isEmpty,
              envelope.error.decodeIssues.isEmpty, let data = envelope.data
            else { throw RequestFailure.envelope(envelope.error) }
            try ListAppearanceAcknowledgment.mute(data)
          })
        acknowledged = true
        try await sender.service.validateRequest(lease)
        try Task.checkCancellation()
        await sender.service.finishRequest(lease)
        return .init(outcome: .confirmed(.ack), dispatched: true)
      } catch {
        var valid = true
        if let captured {
          do { try await sender.service.validateRequest(captured) } catch { valid = false }
          await sender.service.finishRequest(captured)
        }
        return dispatch.failure(
          valid ? error : OwnershipError.superseded,
          acknowledged: acknowledged)
      }
    }
  }
}
