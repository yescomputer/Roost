import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import Synchronization
import Testing

@testable import RoostUI

@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct SearchModelOwnershipTests {
  @Test(arguments: ["safety", "list"])
  func repeatedDisplayReadsShareWorkAndFailedFreshReadsKeepValuesButBlockWrites(_ route: String)
    async throws
  {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let safety = SearchSafetyModel(
      source: LiveSearchSafety(context: s.context), owner: s.base.owner)
    let list = ListAppearanceModel(
      muting: LiveListAppearance(context: s.context), banners: nil, owner: s.base.owner)
    let load: @MainActor () async -> Void = {
      if route == "safety" {
        await safety.loadIfNeeded()
      } else {
        await list.loadIfNeeded("SYNTHETIC-list", owner: s.base.owner)
      }
    }
    let fresh: @MainActor () async -> Void = {
      if route == "safety" {
        await safety.load()
      } else {
        _ = await list.load("SYNTHETIC-list", owner: s.base.owner)
      }
    }
    let known: @MainActor () -> Bool = {
      route == "safety" ? safety.value != nil : list.states["SYNTHETIC-list"]?.value != nil
    }
    let writable: @MainActor () -> Bool = {
      route == "safety" ? safety.writable : list.canMute("SYNTHETIC-list")
    }
    await s.transport.arm(route == "safety" ? "searchSafetyReadonly" : "ListByRestId")
    let first = Task { await load() }
    _ = try await s.transport.held.next()
    let rebuilt = Task { await load() }
    first.cancel()  // A disappearing row must not cancel the model's shared display read.
    s.transport.release.release()
    await first.value
    await rebuilt.value
    for _ in 0..<3 { await load() }
    #expect(await s.transport.requests.count == 1)
    #expect(known() && writable())

    let entered = TestEvents<Void>()
    let release = TestSuspension()
    await s.transport.configure(after: { _, _ in
      entered.send(())
      try await release.wait()
      throw URLError(.notConnectedToInternet)
    })
    let refresh = Task { await fresh() }
    _ = try await entered.next()
    // The shown values stay through the refresh and its failure; writes wait for a read.
    #expect(known() && !writable())
    release.release()
    await refresh.value
    #expect(known() && !writable())
    let afterFailure = await s.transport.requests.count
    #expect(afterFailure > 1)
    await s.transport.configure()
    await load()
    #expect(known() && writable())
    // A failed read is not reused: the next display read fetches exactly once more. How often
    // the pipeline retried the failed read is the endpoint's retry policy.
    #expect(await s.transport.requests.count == afterFailure + 1)
  }

  @Test func listHeaderAndEditorShareOnlyTheReadThatIsStillRunning() async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let entered = TestEvents<Void>()
    let release = TestSuspension()
    await s.transport.configure(after: { _, _ in
      entered.send(())
      try await release.wait()
    })
    let model = ListAppearanceModel(
      muting: LiveListAppearance(context: s.context), banners: nil, owner: s.base.owner)
    let header = Task { await model.load("SYNTHETIC-list", owner: s.base.owner) }
    _ = try await entered.next()
    let joining = TestEvents<Void>()
    let editor = Task {
      joining.send(())
      return await model.load("SYNTHETIC-list", owner: s.base.owner)
    }
    _ = try await joining.next()
    #expect(await s.transport.requests.count == 1)
    release.release()
    let first = await header.value
    let second = await editor.value
    #expect(first != nil && first == second)
    #expect(model.revision == 1 && model.busy.isEmpty)
    let later = await model.load("SYNTHETIC-list", owner: s.base.owner)
    #expect(later?.observation != first?.observation)
    #expect(await s.transport.requests.count == 2)
  }

  @Test func rejectedAppearanceObservationDoesNotBecomeAFreshEditorRead() async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let read = try await LiveListAppearance(context: s.context).read(
      "SYNTHETIC-list", owner: s.base.owner, fresh: true)
    let model = ListAppearanceModel(
      muting: RepeatedAppearanceRead(value: read), banners: nil, owner: s.base.owner)
    #expect(await model.load("SYNTHETIC-list", owner: s.base.owner) == read)
    #expect(await model.load("SYNTHETIC-list", owner: s.base.owner) == nil)
    #expect(model.states["SYNTHETIC-list"]?.failed == true)
    // The first read stays shown; the rejected one cannot make it writable.
    #expect(model.states["SYNTHETIC-list"]?.value == read.value)
    #expect(!model.canMute("SYNTHETIC-list"))
  }

  @Test(arguments: ["safety", "muting", "languages"], [false, true])
  func stoppedModelDropsLateServiceSuccessAndFailure(_ route: String, _ failure: Bool) async throws
  {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let entered = TestEvents<Void>()
    let release = TestSuspension()
    await s.transport.configure(after: { _, _ in
      entered.send(())
      try await release.wait()
      if failure { throw URLError(.networkConnectionLost) }
    })
    if route == "safety" {
      let model = SearchSafetyModel(
        source: LiveSearchSafety(context: s.context), owner: s.base.owner)
      let job = Task { await model.load() }
      _ = try await entered.next()
      model.stop()
      release.release()
      await job.value
      #expect(model.value == nil && model.isInvalidated && !model.loading && !model.failed)
    } else if route == "muting" {
      let model = ListAppearanceModel(
        muting: LiveListAppearance(context: s.context), banners: nil, owner: s.base.owner)
      let job = Task { await model.load("SYNTHETIC-list", owner: s.base.owner) }
      _ = try await entered.next()
      model.stop()
      release.release()
      _ = await job.value
      #expect(model.isInvalidated && model.states.isEmpty && model.busy.isEmpty)
    } else {
      // The language source is still the production live source; only its HTTP body is replaced.
      let payload = SearchReadShapeTests.wire(.languages, .valid, owner: s.base.owner)
      let boundary = SearchLanguagesBoundary(payload: payload, failure: failure)
      let context = try s.contextForTest(boundary)
      let model = SearchLanguagesModel(owner: s.base.owner)
      let job = Task {
        await model.load(owner: s.base.owner, source: LiveSearchLanguages(context: context))
      }
      _ = try await boundary.entered.next()
      model.stop()
      boundary.release.release()
      await job.value
      #expect(model.values.isEmpty && !model.loading && !model.failed)
    }
  }

  @Test func searchSafetyOptimisticTogglesQueueUseSinglePOSTAndRollBackOnRefusal() async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let model = SearchSafetyModel(
      source: LiveSearchSafety(context: s.context), owner: s.base.owner)
    await model.loadIfNeeded()
    let requestsAfterLoad = await s.transport.requests.count
    #expect(model.value == SearchSafety(optInBlocking: true, optInFiltering: true))
    await s.transport.arm("searchSafety")
    let first = Task { await model.change(.filtering, enabled: false) }
    _ = try await s.transport.held.next()
    #expect(model.value?.optInFiltering == false && model.isPending(.filtering) && model.writable)
    let second = Task { await model.change(.blocking, enabled: false) }
    try await waitForObservation { model.isPending(.blocking) }
    #expect(model.value == SearchSafety(optInBlocking: false, optInFiltering: false))
    s.transport.release.release()
    await first.value
    await second.value
    #expect(!model.busy && model.value == SearchSafety(optInBlocking: false, optInFiltering: false))
    let writeRequests = Array((await s.transport.requests).dropFirst(requestsAfterLoad))
    #expect(writeRequests.count == 2 && writeRequests.allSatisfy { $0.httpMethod == "POST" })

    await s.transport.configure(.refusal)
    await model.change(.filtering, enabled: true)
    #expect(
      model.result?.outcome == .refused([186])
        && model.value == SearchSafety(optInBlocking: false, optInFiltering: false)
        && !model.isPending(.filtering))
  }

  @Test func cancellingDispatchedSafetyWriteEndsPromptlyWithUnknownBarrierAndRecoversAfterLoad()
    async throws
  {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let source = LiveSearchSafety(context: s.context)
    let model = SearchSafetyModel(source: source, owner: s.base.owner)
    await model.loadIfNeeded()
    await s.transport.arm("searchSafety")
    let first = Task { await model.change(.filtering, enabled: false) }
    _ = try await s.transport.held.next()
    let queued = Task { await model.change(.blocking, enabled: false) }
    try await waitForObservation { model.isPending(.blocking) }
    // Cancel without releasing transport: the dispatched write settles promptly with unknown.
    first.cancel()
    await first.value
    await queued.value
    #expect(
      !model.busy && model.pendingSettings.isEmpty && model.value == nil && !model.writable
        && model.result?.outcome == .unknown && model.result?.dispatched == true)
    #expect(await s.transport.writes.count == 1)

    await model.change(.blocking, enabled: false)
    #expect(await s.transport.writes.count == 1)
    let blocked = await source.change(.blocking, enabled: false, owner: s.base.owner)
    #expect(blocked.outcome == .unknown && blocked.dispatched)
    #expect(await s.transport.writes.count == 1)

    await model.load()
    #expect(
      model.value == SearchSafety(optInBlocking: true, optInFiltering: false) && model.writable
        && model.result == nil)
    await model.change(.blocking, enabled: false)
    #expect(
      model.value == SearchSafety(optInBlocking: false, optInFiltering: false)
        && model.result?.outcome == .confirmed(.ack) && !model.busy)
    #expect(await s.transport.writes.count == 2)
  }

  @Test
  func cancellingQueuedSafetyWriteSkipsPostWithoutCancellingPredecessorOrReorderingSuccessor()
    async throws
  {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let model = SearchSafetyModel(
      source: LiveSearchSafety(context: s.context), owner: s.base.owner)
    await model.loadIfNeeded()
    let requestsAfterLoad = await s.transport.requests.count
    await s.transport.arm("searchSafety")
    let first = Task { await model.change(.filtering, enabled: false) }
    _ = try await s.transport.held.next()
    let second = Task { await model.change(.blocking, enabled: false) }
    try await waitForObservation { model.isPending(.blocking) }
    let third = Task { await model.change(.filtering, enabled: true) }
    try await waitForObservation { model.value?.optInFiltering == true }
    second.cancel()
    await second.value
    #expect(
      !model.isPending(.blocking) && model.value?.optInBlocking == true
        && model.isPending(.filtering) && model.value?.optInFiltering == true)
    #expect(await s.transport.writes.count == 1)
    s.transport.release.release()
    await first.value
    await third.value
    #expect(
      !model.busy && model.result?.outcome == .confirmed(.ack) && model.result?.dispatched == true
        && model.value == SearchSafety(optInBlocking: true, optInFiltering: true))
    let writeRequests = Array((await s.transport.requests).dropFirst(requestsAfterLoad))
    try #require(writeRequests.count == 2 && writeRequests.allSatisfy { $0.httpMethod == "POST" })
    let payloads = try writeRequests.map { request in
      try JSONDecoder().decode(SearchSafety.self, from: try #require(request.httpBody))
    }
    #expect(
      payloads == [
        SearchSafety(optInBlocking: true, optInFiltering: false),
        SearchSafety(optInBlocking: true, optInFiltering: true),
      ])
  }

  @Test func cancellingQueuedSameFieldSafetyToggleRestoresPriorIntentAndPreservesFIFO() async throws
  {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let model = SearchSafetyModel(
      source: LiveSearchSafety(context: s.context), owner: s.base.owner)
    await model.loadIfNeeded()
    let requestsAfterLoad = await s.transport.requests.count
    await s.transport.arm("searchSafety")
    let first = Task { await model.change(.filtering, enabled: false) }
    _ = try await s.transport.held.next()
    let second = Task { await model.change(.filtering, enabled: true) }
    try await waitForObservation { model.value?.optInFiltering == true }
    let third = Task { await model.change(.filtering, enabled: false) }
    try await waitForObservation { model.value?.optInFiltering == false }
    third.cancel()
    await third.value
    #expect(model.value?.optInFiltering == true && model.isPending(.filtering))
    #expect(await s.transport.writes.count == 1)
    s.transport.release.release()
    await first.value
    await second.value
    #expect(
      !model.busy && model.value == SearchSafety(optInBlocking: true, optInFiltering: true)
        && model.result?.outcome == .confirmed(.ack) && model.result?.dispatched == true)
    let writeRequests = Array((await s.transport.requests).dropFirst(requestsAfterLoad))
    try #require(writeRequests.count == 2 && writeRequests.allSatisfy { $0.httpMethod == "POST" })
    let payloads = try writeRequests.map { request in
      try JSONDecoder().decode(SearchSafety.self, from: try #require(request.httpBody))
    }
    #expect(
      payloads == [
        SearchSafety(optInBlocking: true, optInFiltering: false),
        SearchSafety(optInBlocking: true, optInFiltering: true),
      ])
  }

  @Test func cancellingUndispatchedSafetyWriteRollsBackWithoutUnknownBarrierAndLetsSuccessorRun()
    async throws
  {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let material = HeldSafetyMaterial()
    defer { material.release.release() }
    let context = LiveRequestContext(
      service: s.base.accounts,
      pipeline: RequestPipeline(
        transport: s.transport,
        scheduler: try RequestScheduler(maximumRequests: 200, maximumPerOrigin: 30)),
      webClient: material,
      transactions: BrowserMaterialCache(generator: PostActionTestTransactions(fault: .none)))
    let model = SearchSafetyModel(source: LiveSearchSafety(context: context), owner: s.base.owner)
    await model.loadIfNeeded()
    let requestsAfterLoad = await s.transport.requests.count
    material.arm()
    let first = Task { await model.change(.filtering, enabled: false) }
    _ = try await material.held.next()
    let second = Task { await model.change(.blocking, enabled: false) }
    try await waitForObservation { model.isPending(.blocking) }
    first.cancel()
    await first.value
    await second.value
    #expect(
      !model.busy && model.writable && model.result?.outcome == .confirmed(.ack)
        && model.result?.dispatched == true
        && model.value == SearchSafety(optInBlocking: false, optInFiltering: true))
    let writeRequests = Array((await s.transport.requests).dropFirst(requestsAfterLoad))
    try #require(writeRequests.count == 1 && writeRequests[0].httpMethod == "POST")
    let posted = try JSONDecoder().decode(
      SearchSafety.self, from: try #require(writeRequests[0].httpBody))
    #expect(posted == SearchSafety(optInBlocking: false, optInFiltering: true))

    let ready = TestEvents<Void>()
    let go = TestSuspension()
    let preCancelled = Task {
      ready.send(())
      try? await go.wait()
      await model.change(.filtering, enabled: false)
    }
    _ = try await ready.next()
    preCancelled.cancel()
    go.release()
    await preCancelled.value
    #expect(
      model.value == SearchSafety(optInBlocking: false, optInFiltering: true) && !model.busy
        && model.writable)
    #expect(await s.transport.writes.count == 1)
  }

  @Test func stoppingSafetyModelCancelsDispatchedWritePromptlyAndDropsQueuedWrites() async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let model = SearchSafetyModel(
      source: LiveSearchSafety(context: s.context), owner: s.base.owner)
    await model.loadIfNeeded()
    await s.transport.arm("searchSafety")
    let first = Task { await model.change(.filtering, enabled: false) }
    _ = try await s.transport.held.next()
    let second = Task { await model.change(.blocking, enabled: false) }
    try await waitForObservation { model.isPending(.blocking) }
    model.stop()
    await first.value
    await second.value
    #expect(
      model.isInvalidated && !model.busy && model.pendingSettings.isEmpty && model.value == nil
        && model.result == nil)
    #expect(await s.transport.writes.count == 1)
  }
}

private final class HeldSafetyMaterial: WebClientMaterialProviding, Sendable {
  private let base = PostActionTestMaterial(.none)
  private let armed = Mutex(false)
  let held = TestEvents<Void>()
  let release = TestSuspension()
  init() { base.ready.withLock { $0 = true } }
  func arm() { armed.withLock { $0 = true } }
  func material(for owner: AccountRef, profile: BrowserProfile) async throws -> WebClientMaterial {
    let shouldHold = armed.withLock { flag in
      guard flag else { return false }
      flag = false
      return true
    }
    if shouldHold {
      held.send(())
      try await release.wait()
    }
    return try await base.material(for: owner, profile: profile)
  }
  func discard(_ account: AccountID) async {
    await base.discard(account)
  }
}

private struct RepeatedAppearanceRead: ListMuting {
  let value: ListAppearanceRead
  func read(_ listID: String, owner: AccountRef, fresh: Bool) async throws -> ListAppearanceRead {
    value
  }
  func changeMuting(_ enabled: Bool, listID: String, owner: AccountRef) async
    -> PostActionResult<ListAppearanceRead>
  {
    .init(outcome: .notSent(.unavailable), dispatched: false)
  }
}

private actor SearchLanguagesBoundary: HTTPTransport {
  let payload: JSONValue
  let failure: Bool
  let entered = TestEvents<Void>()
  let release = TestSuspension()
  init(payload: JSONValue, failure: Bool) {
    self.payload = payload
    self.failure = failure
  }
  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    entered.send(())
    try await release.wait()
    if failure { throw URLError(.networkConnectionLost) }
    return NetworkResponse(
      url: try #require(request.url), status: 200, body: try JSONEncoder().encode(payload))
  }
}
extension SearchListMutationSystem {
  func contextForTest(_ transport: any HTTPTransport) throws -> LiveRequestContext {
    let material = PostActionTestMaterial(.none)
    material.ready.withLock { $0 = true }
    return LiveRequestContext(
      service: base.accounts,
      pipeline: RequestPipeline(
        transport: transport, scheduler: try RequestScheduler(maximumRequests: 100)),
      webClient: material,
      transactions: BrowserMaterialCache(generator: PostActionTestTransactions(fault: .none)))
  }
}
