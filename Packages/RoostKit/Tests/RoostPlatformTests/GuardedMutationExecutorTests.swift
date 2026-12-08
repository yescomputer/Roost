import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostPlatform
import RoostTestSupport
import Testing

@testable import RoostApplication
@testable import RoostLive
@testable import RoostNetworking

struct GuardedMutationExecutorTests {
  private let owner = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)

  @Test func executorSerializesPerKeyAndClearsUnknownBarrierOnlyOnNewerObservation() async throws {
    let clock = RequestObservationClock()
    let executor = GuardedMutationExecutor<String, Int>()
    let started = TestEvents<Void>()
    let release = TestSuspension()

    let first = Task {
      await executor.execute(key: "k1", owner: owner, observations: clock) { _ in
        started.send(())
        try? await release.wait()
        return PostActionResult(outcome: .unknown, dispatched: true)
      }
    }
    _ = try await started.next()

    // Concurrent mutation on the same key is rejected without sending.
    let concurrent = await executor.execute(key: "k1", owner: owner, observations: clock) { _ in
      Issue.record("Concurrent mutation on same key must not run")
      return PostActionResult(outcome: .confirmed(.readBack), dispatched: true, value: 1)
    }
    #expect(concurrent.outcome == .notSent(.unavailable) && !concurrent.dispatched)

    // Independent key runs concurrently without waiting for k1.
    let sibling = await executor.execute(key: "k2", owner: owner, observations: clock) { _ in
      PostActionResult(outcome: .confirmed(.readBack), dispatched: true, value: 2)
    }
    #expect(sibling.outcome == .confirmed(.readBack) && sibling.value == 2)

    let olderObservation = try clock.begin(owner)
    release.release()
    let unknownResult = await first.value
    #expect(unknownResult.outcome == .unknown)

    // An observation taken before the unknown barrier cannot clear it.
    executor.clearUnknownBarrierIfNewer(key: "k1", observation: olderObservation)
    let blocked = await executor.execute(key: "k1", owner: owner, observations: clock) { _ in
      Issue.record("Unknown barrier must block retries until a newer observation clears it")
      return PostActionResult(outcome: .confirmed(.readBack), dispatched: true, value: 3)
    }
    #expect(blocked.outcome == .unknown && blocked.attempt == unknownResult.attempt)

    // A strictly newer observation clears the barrier and allows a fresh write.
    let newerObservation = try clock.begin(owner)
    executor.clearUnknownBarrierIfNewer(key: "k1", observation: newerObservation)
    let recovered = await executor.execute(key: "k1", owner: owner, observations: clock) { _ in
      PostActionResult(outcome: .confirmed(.readBack), dispatched: true, value: 4)
    }
    #expect(recovered.outcome == .confirmed(.readBack) && recovered.value == 4)
  }

  @Test @MainActor func challengePolicyStopWithoutReplayNeverReplaysChallengedWrite() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let browser = try #require(f.service.browserProfile(for: owner))
    let url = URL(string: "https://x.com/i/api/test/write")!
    let origins: Set<NetworkOrigin> = [try NetworkOrigin(url)]
    let endpoint = try PipelineEndpoint(
      key: EndpointKey(
        contractID: "TEST-WRITE", channel: .web, operationID: nil, path: url.path,
        encoding: .form, profileVersion: 1),
      sourceDigest: "fixture", baseURL: url, method: "POST",
      action: .write, idempotent: false, graphQL: false,
      requiredRoots: [], maximumBytes: 4096,
      timeout: TimeoutProfile(name: "test-write", idleSeconds: 5, overall: .seconds(10)),
      headers: HeaderProfile.browser(browser, origins: origins),
      redirects: RedirectPolicy(maximumHops: 0, allowedOrigins: origins),
      retry: RetryPolicy(maximumAttempts: 1), challenge: .cloudflare)

    let challengeBody = Data("<html>Just a moment...</html>".utf8)
    let transport = StubHTTPTransport(responses: [
      NetworkResponse(
        url: url, status: 403, headers: ["cf-mitigated": "challenge"], body: challengeBody),
      NetworkResponse(url: url, status: 200, body: Data("{}".utf8)),
    ])
    let clock = MonotonicRequestClock()
    let pipeline = RequestPipeline(
      transport: transport,
      scheduler: try RequestScheduler(maximumRequests: 10, maximumPerOrigin: 5, clock: clock),
      clock: clock, gate: OpenGate(), random: { 0.5 })
    let challenges = ChallengeCoordinator()
    let sender = LiveRequestSender(
      service: f.service, pipeline: pipeline, challenges: challenges,
      webClient: nil, transactions: nil, responses: nil, report: nil)

    await #expect(throws: (any Error).self) {
      _ = try await sender.send(
        endpoint, bearer: .none, transactionIDs: false, owner: owner, browser: browser,
        scope: .background, challengePolicy: .stopWithoutReplay,
        record: { _, _ in },
        build: {
          URLRequest.post(
            url, body: Data("a=1".utf8), contentType: "application/x-www-form-urlencoded")
        },
        decode: { _ in () })
    }
    // Sent exactly once; never replayed after challenge.
    #expect(await transport.sent.count == 1)
  }
}
