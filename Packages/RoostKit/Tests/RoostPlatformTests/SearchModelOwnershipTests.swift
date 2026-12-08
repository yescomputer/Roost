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
    await s.transport.configure()
    await load()
    #expect(known() && writable())
    // The safety read is a reviewed GET, so its offline failure was retried once.
    #expect(await s.transport.requests.count == (route == "safety" ? 4 : 3))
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
