import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import RoostUI
import Testing

@testable import RoostLive

actor SensitiveSettingsTransport: HTTPTransport {
  var enabled = false
  var ownerID = "100001"
  var policyOwnerID: String?
  var requests: [URLRequest] = []
  var afterAccount: @Sendable () async throws -> Void = {}
  func setAfterAccount(_ action: @escaping @Sendable () async throws -> Void) {
    afterAccount = action
  }
  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    requests.append(request)
    let url = try #require(request.url)
    #expect(request.httpMethod == "GET")
    let body: JSONValue
    if url.lastPathComponent == "settings.json" {
      body = .object(["display_sensitive_media": .bool(enabled)])
      try await afterAccount()
    } else {
      #expect(url.lastPathComponent == "SensitiveMediaSettingsQuery")
      body = .object([
        "data": .object([
          "viewer": .object([
            "user_results": .object([
              "result": .object([
                "rest_id": .string(policyOwnerID ?? ownerID),
                "sensitive_media_settings": .object([
                  "can_user_allow_sensitive_content": .bool(true),
                  "sensitive_media_settings": .object([
                    "view_adult_content": .string("Warn"),
                    "view_other_content": .string("Warn"),
                    "view_violent_content": .string("Warn"),
                  ]),
                ]),
              ])
            ])
          ])
        ])
      ])
    }
    return NetworkResponse(url: url, status: 200, body: try JSONEncoder().encode(body))
  }
  func changePolicyOwner(_ value: String) { policyOwnerID = value }
}

@MainActor struct SensitiveSettingsServiceTests {
  @Test(.timeLimit(.minutes(1)))
  func writePreflightDoesNotJoinAnOlderDisplayRead() async throws {
    let system = try await UnsentTestSystem.make()
    defer { system.close() }
    let transport = SensitiveSettingsTransport()
    let context = LiveRequestContext(
      service: system.accounts,
      pipeline: RequestPipeline(transport: transport, scheduler: try RequestScheduler()),
      webClient: UnsentTestMaterial(.none),
      transactions: BrowserMaterialCache(generator: UnsentTestTransactions(.none)))
    let service = LiveSensitiveMediaSettings(
      context: context,
      journal: SensitiveSettingsJournal(
        root: try ApplicationSupportRoot.temporaryForTesting(system.root)))
    let entered = TestEvents<Void>()
    let release = TestSuspension()
    defer { release.release() }
    await transport.setAfterAccount {
      entered.send(())
      try await release.wait()
    }
    let display = Task { try await service.read(owner: system.owner) }
    _ = try await entered.next()
    await transport.setAfterAccount {}
    // X already has the desired value. The independent preflight can confirm it while the
    // older display read is still held; using that flight would never reach this assertion.
    let result = await service.change(false, owner: system.owner)
    #expect(result.outcome == .confirmed(.ack) && !result.dispatched)
    let requests = await transport.requests
    let paths = requests.compactMap { $0.url?.lastPathComponent }
    #expect(paths.filter { $0 == "settings.json" }.count == 2)
    #expect(paths.contains("SensitiveMediaSettingsQuery"))
    #expect(requests.allSatisfy { $0.httpMethod == "GET" })
    release.release()
    #expect(try await display.value.displaySensitiveMedia == false)
  }

  @Test(.timeLimit(.minutes(1)))
  func settingsDisplaySharesOneReadAndRefreshFailureKeepsTheOldValueButBlocksWrites() async throws {
    let system = try await UnsentTestSystem.make()
    defer { system.close() }
    let transport = SensitiveSettingsTransport()
    let model = SensitiveMediaSettingsModel(
      source: try source(system, transport: transport), owner: system.owner)
    let entered = TestEvents<Void>()
    let release = TestSuspension()
    await transport.setAfterAccount {
      entered.send(())
      try await release.wait()
    }
    let first = Task { await model.loadIfNeeded() }
    _ = try await entered.next()
    let rebuilt = Task { await model.loadIfNeeded() }
    first.cancel()
    release.release()
    await first.value
    await rebuilt.value
    for _ in 0..<3 { await model.loadIfNeeded() }
    #expect(model.value?.displaySensitiveMedia == false && model.writable)
    #expect(await transport.requests.count == 2)
    await transport.setAfterAccount { throw URLError(.notConnectedToInternet) }
    await model.load()
    // The shown settings (and the masks that follow them) stay; writes wait for a read.
    #expect(model.value?.displaySensitiveMedia == false && model.failed && !model.writable)
    await transport.setAfterAccount {}
    await model.loadIfNeeded()
    #expect(model.value?.adult == .warn && model.writable)
    let paths = await transport.requests.compactMap { $0.url?.lastPathComponent }
    // Initial read (1+1), failed refresh (2 retries on account + concurrent policy), recovery read (1+1).
    #expect(paths.filter { $0 == "settings.json" }.count == 4)
    #expect(paths.filter { $0 == "SensitiveMediaSettingsQuery" }.count >= 2)
  }

  func source(_ system: UnsentTestSystem, transport: SensitiveSettingsTransport) throws
    -> LiveSensitiveMediaSettings
  {
    LiveSensitiveMediaSettings(
      context: LiveRequestContext(
        service: system.accounts,
        pipeline: RequestPipeline(transport: transport, scheduler: try RequestScheduler()),
        webClient: UnsentTestMaterial(.none),
        transactions: BrowserMaterialCache(generator: UnsentTestTransactions(.none))))
  }
  @Test func readsBothSourcesWithExactWireAndDoesNotWrite() async throws {
    let system = try await UnsentTestSystem.make()
    defer { system.close() }
    let transport = SensitiveSettingsTransport()
    let value = try await source(system, transport: transport).read(owner: system.owner)
    #expect(value.displaySensitiveMedia == false && value.canAllow == true && value.adult == .warn)
    let sent = await transport.requests
    #expect(sent.count == 2 && sent.allSatisfy { $0.httpMethod == "GET" && $0.httpBody == nil })
    let account = try #require(
      sent.first { $0.url?.path == "/1.1/account/settings.json" }?.url)
    let record = try #require(EndpointRegistry.bundled.reviewed(.xRest01Web2))
    #expect(account.host == "api.x.com" && account.path == "/1.1/account/settings.json")
    #expect(
      URLComponents(url: account, resolvingAgainstBaseURL: false)?.queryItems == record.queryItems)
    let policy = try #require(
      sent.first { $0.url?.lastPathComponent == "SensitiveMediaSettingsQuery" }?.url)
    #expect(
      URLComponents(url: policy, resolvingAgainstBaseURL: false)?.queryItems
        == [URLQueryItem(name: "variables", value: "{}")])
    #expect(sent.allSatisfy { $0.value(forHTTPHeaderField: "x-client-transaction-id") != nil })
  }
  @Test func sessionReplacedBetweenSourcesCannotInstallMixedSnapshot() async throws {
    let system = try await UnsentTestSystem.make()
    defer { system.close() }
    let transport = SensitiveSettingsTransport()
    await transport.setAfterAccount { _ = try await system.loginAgain() }
    await #expect(throws: (any Error).self) {
      try await source(system, transport: transport).read(owner: system.owner)
    }
    #expect(await transport.requests.count <= 2)
  }
  @Test func policyForAnotherViewerIsRejected() async throws {
    let system = try await UnsentTestSystem.make()
    defer { system.close() }
    let transport = SensitiveSettingsTransport()
    await transport.changePolicyOwner("100002")
    await #expect(throws: RequestFailure.self) {
      try await source(system, transport: transport).read(owner: system.owner)
    }
    #expect(await transport.requests.count == 2)
  }

  @Test func cachedSensitiveMediaToggleUsesSinglePOSTAndRollsBackOnRefusal() async throws {
    let system = try await PostActionsTestSystem.make()
    defer { system.base.close() }
    let service = LiveSensitiveMediaSettings(
      context: system.context,
      journal: SensitiveSettingsJournal(
        root: try ApplicationSupportRoot.temporaryForTesting(system.base.root)))
    let model = SensitiveMediaSettingsModel(source: service, owner: system.base.owner)
    await model.loadIfNeeded()
    let requestsAfterLoad = await system.transport.requests.count
    #expect(model.value?.displaySensitiveMedia == false && model.writable)
    await model.change(true)
    #expect(
      model.value?.displaySensitiveMedia == true && model.result?.outcome == .confirmed(.ack)
        && !model.busy)
    let writeRequests = Array((await system.transport.requests).dropFirst(requestsAfterLoad))
    #expect(writeRequests.count == 1 && writeRequests[0].httpMethod == "POST")

    await system.transport.configureFault(.refusal)
    await model.change(false)
    #expect(
      model.result?.outcome == .refused([186]) && model.value?.displaySensitiveMedia == true
        && !model.busy)
  }
}
