import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol

public actor LiveProfileRelationships: ProfileRelationshipChanging {
  let sender: LiveRequestSender
  private struct Key: Hashable, Sendable {
    let owner: AccountRef
    let target: UserIdentity
  }
  private let mutations = GuardedMutationExecutor<Key, ProfileRelationshipRead>()
  public init(context: LiveRequestContext) { sender = context.sender }
  public func relationship(_ target: UserIdentity, owner: AccountRef, fresh: Bool = false)
    async throws -> ProfileRelationshipRead
  {
    guard !target.userID.isEmpty, target.provider == owner.id.provider,
      let browser = await sender.service.browserProfile(for: owner),
      let record = EndpointRegistry.bundled.reviewed(.rweb074Web1),
      let baseURL = record.baseURL
    else { throw PostManagementError.unavailable }
    let profile = try ReviewedTypeaheadCatalog.make(record, url: baseURL, browser: browser)
    var components = URLComponents(url: profile.endpoint.baseURL, resolvingAgainstBaseURL: false)
    components?.queryItems =
      profile.fixedQuery + [URLQueryItem(name: "user_id", value: target.userID)]
    guard let url = components?.url else { throw PostManagementError.unavailable }
    let result = try await sender.send(
      profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs,
      owner: owner, browser: browser, readNotBefore: fresh ? .now : nil,
      challengePolicy: .stopWithoutReplay,
      record: { failure, status in
        self.sender.recordSettings(
          contractID: "RWEB-074", action: "relationship-read", failure: failure, status: status)
      }, build: { URLRequest(url: url) },
      decode: { envelope in
        guard envelope.error.transportStatus == 200, envelope.error.serviceErrors.isEmpty,
          envelope.error.decodeIssues.isEmpty, let data = envelope.data
        else { throw PostActionDecodeError.incomplete }
        return ProfileRelationshipRead(
          value: try ProfileRelationship.decode(data, owner: owner, target: target),
          observation: envelope.observation)
      })
    let key = Key(owner: owner, target: target)
    if fresh, result.value.following != nil, result.value.wantRetweets != nil {
      mutations.clearUnknownBarrierIfNewer(key: key, observation: result.observation)
    }
    return result
  }

  public func changeReposts(_ enabled: Bool, target: UserIdentity, owner: AccountRef) async
    -> PostActionResult<ProfileRelationshipRead>
  {
    guard target.userID != owner.id.userID, !target.userID.isEmpty,
      target.provider == owner.id.provider
    else { return .init(outcome: .notSent(.unavailable), dispatched: false) }
    let key = Key(owner: owner, target: target)
    return await mutations.execute(key: key, owner: owner, observations: sender.observations) {
      dispatched in
      var captured: SessionRequest?
      var acknowledged = false
      do {
        guard let browser = await sender.service.browserProfile(for: owner) else {
          throw PostManagementError.unavailable
        }
        let lease = try await sender.service.beginRequest(owner: owner, scope: .background)
        captured = lease
        // The profile's loaded relationship offered this control; X's response confirms it.
        guard let record = EndpointRegistry.bundled.reviewed(.xRest12Web1),
          let url = record.baseURL
        else { throw PostManagementError.unavailable }
        let endpoint = try record.writeEndpoint(
          url: url, browser: browser, graphQL: false, maximumBytes: 1024 * 1024,
          timeout: "profile-reposts-change")
        let values = try record.variables(adding: [
          "id": .string(target.userID), "retweets": .string(enabled ? "true" : "false"),
        ])
        let body = FormEncoder.encode(
          try values.sorted { $0.key < $1.key }.map {
            guard let text = $0.value.stringValue else { throw PostManagementError.unavailable }
            return FormField($0.key, text)
          })
        let ack: ProfileRelationshipRead = try await sender.send(
          endpoint, bearer: .webClient, transactionIDs: record.transactionID == .required,
          owner: owner, browser: browser, scope: .background,
          challengePolicy: .stopWithoutReplay,
          beforeSend: { try await self.sender.service.validateRequest(lease) },
          wasDispatched: { dispatched.mark() },
          record: { failure, status in
            self.sender.recordSettings(
              contractID: "X-REST-12", action: "reposts-write", failure: failure, status: status)
          },
          build: { .post(url, body: body, contentType: "application/x-www-form-urlencoded") },
          decode: { envelope in
            guard envelope.error.transportStatus == 200, envelope.error.serviceErrors.isEmpty,
              envelope.error.decodeIssues.isEmpty,
              let data = envelope.data
            else { throw PostActionDecodeError.incomplete }
            // The observed answer names the friendship but echoes its earlier repost value; the
            // identity-checked 200 is the confirmation, and the requested value is the new state.
            let returned = try ProfileRelationship.decode(
              .array([data]), owner: owner, target: target)
            guard returned.following != false else { throw PostActionDecodeError.incomplete }
            return ProfileRelationshipRead(
              value: ProfileRelationship(
                source: returned.source, target: returned.target,
                following: returned.following ?? true, wantRetweets: enabled),
              observation: envelope.observation)
          })
        acknowledged = true
        try await sender.service.validateRequest(lease)
        try Task.checkCancellation()
        await sender.service.finishRequest(lease)
        return .init(
          outcome: .confirmed(.ack), dispatched: true, value: ack, observation: ack.observation)
      } catch {
        var valid = true
        if let captured {
          do { try await sender.service.validateRequest(captured) } catch { valid = false }
          await sender.service.finishRequest(captured)
        }
        return dispatched.failure(
          valid ? error : OwnershipError.superseded, acknowledged: acknowledged)
      }
    }
  }
}
