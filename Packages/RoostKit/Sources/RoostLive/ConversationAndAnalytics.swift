public import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol

public actor LivePostActions: ConversationMuting, PostAnalyticsReading {
  let sender: LiveRequestSender
  let verifier: any ThreadPostVerifying
  let now: @Sendable () -> Date
  let observations: RequestObservationClock
  private struct MuteKey: Hashable, Sendable {
    let owner: AccountRef
    let conversation: PostIdentity
  }
  private let muteMutations = GuardedMutationExecutor<MuteKey, Bool>()
  private var muteResults: [MuteKey: PostActionResult<Bool>] = [:]
  public init(
    context: LiveRequestContext, verifier: (any ThreadPostVerifying)? = nil,
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    sender = context.sender
    self.verifier = verifier ?? LiveThreadPostVerifier(context: context)
    self.now = now
    observations = context.observations
  }
  public func analytics(_ post: PostIdentity, createdAt known: Date?, owner: AccountRef)
    async throws -> PostAnalytics
  {
    guard !post.postID.isEmpty, post.provider == owner.id.provider,
      let browser = await sender.service.browserProfile(for: owner)
    else { throw PostManagementError.unavailable }
    let lease = try await sender.service.beginRequest(owner: owner, scope: .page)
    do {
      let createdAt: Date
      if let known {
        createdAt = known
      } else {
        let detail = try await verifier.detail(post, owner: owner)
        guard detail.post == post, detail.author.userID == owner.id.userID,
          detail.managementAvailable || detail.contentWarningVisible, let date = detail.createdAt
        else { throw PostManagementError.unavailable }
        createdAt = date
      }
      var values = try PostAnalytics.times(createdAt: createdAt, now: now())
      values["restId"] = .string(post.postID)
      guard let record = EndpointRegistry.bundled.reviewed(.rweb073Web1),
        let profile = try ReviewedTimelineCatalog.profile(
          record, browser: browser, maximumRedirectHops: 0, maximumAttempts: 1,
          values: { _ in [:] })
      else { throw PostManagementError.unavailable }
      let payload = try record.graphQLPayload(adding: values)
      try await sender.service.validateRequest(lease)
      let result = try await sender.send(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs,
        owner: owner, browser: browser,
        challengePolicy: .stopWithoutReplay,
        beforeSend: { try await self.sender.service.validateRequest(lease) },
        record: { _, _ in },
        build: {
          try .graphQL(profile.endpoint, payload: payload, headers: profile.requestHeaders)
        },
        decode: { envelope in
          guard envelope.error.transportStatus == 200, envelope.error.serviceErrors.isEmpty,
            envelope.error.decodeIssues.isEmpty, let data = envelope.data
          else { throw PostActionDecodeError.incomplete }
          return try PostAnalytics.decode(data)
        })
      try await sender.service.validateRequest(lease)
      await sender.service.finishRequest(lease)
      return result
    } catch {
      await sender.service.finishRequest(lease)
      throw error
    }
  }

  public func change(
    _ muted: Bool, post: PostIdentity, conversation: PostIdentity, owner: AccountRef
  )
    async -> PostActionResult<Bool>
  {
    await changeMuted(
      muted, post: post, conversation: conversation, owner: owner, allowRetryUnknown: false)
  }
  public func retry(
    _ muted: Bool, post: PostIdentity, conversation: PostIdentity, owner: AccountRef
  ) async -> PostActionResult<Bool> {
    await changeMuted(
      muted, post: post, conversation: conversation, owner: owner, allowRetryUnknown: true)
  }
  public func muteState(_ conversation: PostIdentity, owner: AccountRef) async -> PostActionResult<
    Bool
  >? {
    muteResults[MuteKey(owner: owner, conversation: conversation)]
  }
  private func changeMuted(
    _ muted: Bool, post: PostIdentity, conversation: PostIdentity, owner: AccountRef,
    allowRetryUnknown: Bool
  )
    async -> PostActionResult<Bool>
  {
    let key = MuteKey(owner: owner, conversation: conversation)
    return await muteMutations.execute(
      key: key, owner: owner, observations: observations, allowRetryUnknown: allowRetryUnknown
    ) { dispatched in
      var acknowledged = false
      var captured: SessionRequest?
      do {
        guard !post.postID.isEmpty, !conversation.postID.isEmpty,
          post.provider == owner.id.provider,
          conversation.provider == owner.id.provider,
          let browser = await sender.service.browserProfile(for: owner)
        else { throw PostManagementError.unavailable }
        let lease = try await sender.service.beginRequest(owner: owner, scope: .background)
        captured = lease
        // The row that offered this control names the conversation; X's ack confirms it.
        let recordID: EndpointID = muted ? .rweb071Web1 : .rweb072Web1
        guard let record = EndpointRegistry.bundled.reviewed(recordID), let url = record.baseURL
        else { throw PostManagementError.unavailable }
        let endpoint = try record.writeEndpoint(
          url: url, browser: browser, graphQL: false, maximumBytes: 1024 * 1024,
          timeout: "conversation-mute")
        let values = try record.variables(adding: ["tweet_id": .string(post.postID)])
        let form = FormEncoder.encode(
          try values.sorted { $0.key < $1.key }.map {
            guard let value = $0.value.stringValue else { throw PostManagementError.unavailable }
            return FormField($0.key, value)
          })
        let writeObservation = try observations.begin(owner)
        let acknowledgement = try await sender.send(
          endpoint, bearer: .webClient, transactionIDs: record.transactionID == .required,
          owner: owner, browser: browser, scope: .background,
          challengePolicy: .stopWithoutReplay,
          beforeSend: { try await self.sender.service.validateRequest(lease) },
          wasDispatched: { dispatched.mark() }, record: { _, _ in },
          build: { .post(url, body: form, contentType: "application/x-www-form-urlencoded") },
          decode: { envelope in
            guard envelope.error.transportStatus == 200, let data = envelope.data else {
              throw PostActionDecodeError.incomplete
            }
            try PostActionAcknowledgement.conversation(data, post: post)
            return envelope.observation
          })
        acknowledged = true
        try await sender.service.validateRequest(lease)
        await sender.service.finishRequest(lease)
        let result = PostActionResult(
          outcome: .confirmed(.ack), dispatched: true, value: muted,
          observation: acknowledgement ?? writeObservation)
        muteResults[key] = result
        return result
      } catch {
        if let captured { await sender.service.finishRequest(captured) }
        let result: PostActionResult<Bool> = dispatched.failure(error, acknowledged: acknowledged)
        if muteResults[key]?.outcome != .unknown || result.outcome == .confirmed(.ack)
          || result.outcome == .confirmed(.readBack)
        {
          muteResults[key] = result
        }
        return muteResults[key] ?? result
      }
    }
  }
}
