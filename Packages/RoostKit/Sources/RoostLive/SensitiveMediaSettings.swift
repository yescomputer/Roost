import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol
import Synchronization

/// Both reads use Roost's authenticated sender concurrently under one enclosing lease, preventing
/// a mixed snapshot when credentials or the session change between sources.
public struct LiveSensitiveMediaSettings: SensitiveMediaSettingsChanging {
  private final class Cache: Sendable {
    let values = Mutex<[AccountRef: SensitiveMediaSettings]>([:])
  }
  let sender: LiveRequestSender
  let journal: (any SensitiveSettingsJournaling)?
  private let cache = Cache()
  public init(context: LiveRequestContext, journal: (any SensitiveSettingsJournaling)? = nil) {
    sender = context.sender
    self.journal = journal
  }
  public func pending(owner: AccountRef) async throws -> SensitiveSettingsAttempt? {
    try await journal?.pending(owner: owner.id)
  }

  public func read(owner: AccountRef) async throws -> SensitiveMediaSettings {
    try await read(owner: owner, reconcile: true, notBefore: .now)
  }
  private func read(
    owner: AccountRef, reconcile: Bool, notBefore: ContinuousClock.Instant? = nil
  ) async throws -> SensitiveMediaSettings {
    guard let browser = await sender.service.browserProfile(for: owner),
      let account = try SettingsRequestProfile.reviewed(
        EndpointRegistry.bundled.reviewed(.xRest01Web2), browser: browser),
      let policies = try ReviewedTimelineCatalog.profile(
        EndpointRegistry.bundled.reviewed(.rweb069Web1), browser: browser,
        maximumRedirectHops: 0, maximumAttempts: 1, values: { _ in [:] }),
      sender.permits(account.read, bearer: account.bearer, transactionIDs: account.transactionIDs),
      sender.permits(
        policies.endpoint, bearer: policies.bearer, transactionIDs: policies.transactionIDs)
    else { throw AccountSettingsError.unconfigured }
    let lease = try await sender.service.beginRequest(owner: owner, scope: .page)
    do {
      var components = URLComponents(url: account.read.baseURL, resolvingAgainstBaseURL: false)
      components?.queryItems = account.readQuery
      guard let url = components?.url else { throw AccountSettingsError.unconfigured }
      let payload = try policies.payload(
        TimelinePageRequest(
          query: QueryIdentity(account: owner.id, timeline: .home), direction: .refresh,
          cursor: nil))
      async let enabledRead: Bool = sender.send(
        account.read, bearer: account.bearer, transactionIDs: account.transactionIDs,
        owner: owner, browser: browser, readNotBefore: notBefore,
        challengePolicy: .stopWithoutReplay,
        record: { record("account-read", contract: "X-REST-01", failure: $0, status: $1) },
        build: { URLRequest(url: url) },
        decode: { envelope in
          guard envelope.error.transportStatus == 200, envelope.error.serviceErrors.isEmpty,
            envelope.error.decodeIssues.isEmpty, let data = envelope.data
          else { throw SettingsReadError.missingValue }
          return try SensitiveMediaSettings.account(data)
        })
      async let policiesRead: SensitiveMediaSettings = sender.send(
        policies.endpoint, bearer: policies.bearer, transactionIDs: policies.transactionIDs,
        owner: owner, browser: browser, readNotBefore: notBefore,
        challengePolicy: .stopWithoutReplay,
        record: { record("policy-read", contract: "RWEB-069", failure: $0, status: $1) },
        build: {
          try .graphQL(policies.endpoint, payload: payload, headers: policies.requestHeaders)
        },
        decode: { envelope in
          guard envelope.error.transportStatus == 200, envelope.error.serviceErrors.isEmpty,
            envelope.error.decodeIssues.isEmpty, let data = envelope.data
          else { throw SettingsReadError.missingValue }
          return try SensitiveMediaSettings.policies(data, userID: owner.id.userID)
        })
      let (enabled, policyResult) = try await (enabledRead, policiesRead)
      var result = policyResult
      try await sender.service.validateRequest(lease)
      try Task.checkCancellation()
      result.displaySensitiveMedia = enabled
      cache.values.withLock { $0[owner] = result }
      // A fresh read settles an earlier attempt no longer in flight, whichever value X now
      // holds: a dropped request must not keep the toggle locked.
      if reconcile, let journal, let pending = try await journal.pending(owner: owner.id),
        await journal.canReconcile(pending)
      {
        try await sender.service.validateRequest(lease)
        try await journal.finish(pending)
      }
      await sender.service.finishRequest(lease)
      return result
    } catch {
      await sender.service.finishRequest(lease)
      throw error
    }
  }

  public func change(_ enabled: Bool, owner: AccountRef) async -> PostActionResult<
    SensitiveMediaSettings
  > {
    let dispatched = PostActionDispatch()
    var acknowledged = false
    var captured: SessionRequest?
    let attempt = SensitiveSettingsAttempt(owner: owner, desired: enabled)
    let claimed = Mutex(false)
    do {
      guard let journal else { throw AccountSettingsError.unconfigured }
      if let pending = try await journal.pending(owner: owner.id) {
        return .init(attempt: pending.id, outcome: .unknown, dispatched: true)
      }
      let cached = cache.values.withLock { $0[owner] }
      let original: SensitiveMediaSettings
      if let cached, cached.canAllow == true, cached.displaySensitiveMedia != nil,
        cached.adult != nil, cached.other != nil, cached.violent != nil
      {
        original = cached
      } else {
        original = try await read(owner: owner)
        if let pending = try await journal.pending(owner: owner.id) {
          return .init(attempt: pending.id, outcome: .unknown, dispatched: true)
        }
      }
      if original.displaySensitiveMedia == enabled {
        return .init(outcome: .confirmed(.ack), dispatched: false, value: original)
      }
      guard original.canAllow == true, original.displaySensitiveMedia != nil,
        original.adult != nil, original.other != nil, original.violent != nil,
        let browser = await sender.service.browserProfile(for: owner),
        let record = EndpointRegistry.bundled.reviewed(.xRest01Web3),
        let url = record.baseURL
      else { throw AccountSettingsError.unconfigured }
      let lease = try await sender.service.beginRequest(owner: owner, scope: .background)
      captured = lease
      let endpoint = try record.writeEndpoint(
        url: url, browser: browser, graphQL: false,
        maximumBytes: 1024 * 1024, timeout: "sensitive-media-change")
      let values = try record.variables(adding: [
        "display_sensitive_media": .string(enabled ? "true" : "false")
      ])
      let body = FormEncoder.encode(
        try values.sorted { $0.key < $1.key }.map {
          guard let value = $0.value.stringValue else { throw AccountSettingsError.unconfigured }
          return FormField($0.key, value)
        })
      try await sender.send(
        endpoint, bearer: .webClient, transactionIDs: record.transactionID == .required,
        owner: owner, browser: browser, scope: .background,
        challengePolicy: .stopWithoutReplay,
        beforeSend: {
          try await sender.service.validateRequest(lease)
          try await journal.begin(attempt)
          claimed.withLock { $0 = true }
          try await sender.service.validateRequest(lease)
        },
        wasDispatched: { dispatched.mark() },
        record: { self.record("write", contract: "X-REST-01", failure: $0, status: $1) },
        build: { .post(url, body: body, contentType: "application/x-www-form-urlencoded") },
        decode: { envelope in
          guard envelope.error.transportStatus == 200, let data = envelope.data,
            try SensitiveMediaSettings.account(data) == enabled
          else { throw PostActionDecodeError.incomplete }
        })
      acknowledged = true
      try await sender.service.validateRequest(lease)
      try Task.checkCancellation()
      var after = original
      after.displaySensitiveMedia = enabled
      cache.values.withLock { $0[owner] = after }
      if try await journal.pending(owner: owner.id) != nil { try await journal.finish(attempt) }
      await sender.service.finishRequest(lease)
      return .init(outcome: .confirmed(.ack), dispatched: true, value: after)
    } catch {
      if let captured { await sender.service.finishRequest(captured) }
      let result: PostActionResult<SensitiveMediaSettings> = dispatched.failure(
        error, acknowledged: acknowledged)
      if result.outcome == .unknown { cache.values.withLock { $0[owner] = nil } }
      if claimed.withLock({ $0 }), let journal {
        // Cancellation and a replaced session must still release a proven zero-dispatch claim.
        let retired = await Task.detached {
          do {
            if !dispatched.dispatched {
              try await journal.releaseUndispatched(attempt)
            } else if case .refused = result.outcome {
              try await journal.finish(attempt)
            } else {
              var receipt = attempt
              receipt.phase = .unknown
              receipt.dispatched = true
              try await journal.update(receipt)
            }
            return true
          } catch { return false }
        }.value
        if !retired && dispatched.dispatched { return .init(outcome: .unknown, dispatched: true) }
      }
      return result
    }
  }

  func record(_ action: String, contract: String, failure: (any Error)?, status: Int?) {
    sender.recordSettings(
      contractID: contract, action: action, failure: failure, status: status)
  }
}
