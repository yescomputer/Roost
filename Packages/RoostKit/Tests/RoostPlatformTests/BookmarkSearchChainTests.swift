import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostProtocol
import Synchronization
import Testing

@testable import RoostUI

@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct BookmarkSearchChainTests {
  enum Result: CaseIterable, Sendable {
    case nonempty, empty, offline, serverError, cancel, lateOldQuery, rateLimited, accountAccess
  }
  func wait(_ test: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(15))
    while !test() {
      guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
      try await Task.sleep(for: .milliseconds(2))
    }
  }
  @Test(arguments: Result.allCases)
  func serverAndLocalSourcesFollowTheRealReaderPipeline(_ result: Result) async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let transport = SearchShapeTransport(
      SearchReadShapeTests.wire(.bookmarks, result == .empty ? .empty : .valid, owner: s.base.owner)
    )
    let material = PostActionTestMaterial(.none)
    material.ready.withLock { $0 = true }
    let context = LiveRequestContext(
      service: s.base.accounts,
      pipeline: RequestPipeline(
        transport: transport, scheduler: try RequestScheduler(maximumRequests: 100)),
      webClient: material,
      transactions: BrowserMaterialCache(generator: PostActionTestTransactions(fault: .none)))
    let source = LiveTimelineDataSource(context: context, catalog: ReviewedTimelineCatalog())
    let reader = TimelineReader(
      store: TimelineStore(observations: context.observations),
      cache: try TimelineFileCache(root: s.base.root), source: source)
    let model = BookmarkSearchModel(owner: s.base.owner)
    let baseQuery = QueryIdentity(account: s.base.owner.id, timeline: .bookmarks)
    let entries = [
      ProfileTimelineWire.entry(
        "SYNTHETIC-library-entry",
        tweet: ProfileTimelineWire.tweet("SYNTHETIC-library-post", author: "SYNTHETIC-author"))
    ]
    let timeline = try #require(
      ProfileTimelineWire.page(entries).at(["user", "result", "timeline", "timeline"]))
    await transport.replace(
      .object(["data": .object(["bookmark_timeline_v2": .object(["timeline": timeline])])]),
      operation: "Bookmarks")
    model.library.start(
      query: baseQuery, account: s.base.owner, reader: reader, exposureActive: false)
    try await wait { !model.library.rows.isEmpty }
    #expect(model.source == .library)
    if result == .offline || result == .cancel {
      await transport.fail("BookmarkSearchTimeline", cancelled: result == .cancel)
    }
    if result == .serverError {
      await transport.replace(
        SearchReadShapeTests.wire(.bookmarks, .businessError, owner: s.base.owner))
    }
    if result == .rateLimited || result == .accountAccess {
      await transport.status(
        result == .rateLimited ? 429 : 401, operation: "BookmarkSearchTimeline")
    }
    model.submit("SYNTHETIC", owner: s.base.owner)
    let generation = model.generation
    let query = try #require(model.serverQuery)
    model.server.start(query: query, account: s.base.owner, reader: reader, exposureActive: false)
    try await wait {
      if model.server.phase == .failed { return true }
      guard model.server.phase == .ready, let load = model.server.state?.loads[.refresh] else {
        return false
      }
      if case .loading = load { return false }
      return true
    }
    model.serverChanged(generation: generation, owner: s.base.owner)
    if result == .offline || result == .serverError {
      #expect(model.source == .localFallback && model.library.localSearchText == "SYNTHETIC")
      #expect(!model.library.rows.isEmpty)
      await transport.fail(nil)
      await transport.replace(SearchReadShapeTests.wire(.bookmarks, .valid, owner: s.base.owner))
      model.submit("SYNTHETIC retry", owner: s.base.owner)
      let current = model.generation
      model.server.start(
        query: try #require(model.serverQuery), account: s.base.owner, reader: reader,
        exposureActive: false)
      try await wait { !model.server.rows.isEmpty }
      model.serverChanged(generation: current, owner: s.base.owner)
      #expect(model.source == .server)
    } else {
      #expect(model.source == .server)
      if result == .rateLimited {
        #expect(model.server.state?.loads[.refresh] == .failed(.rateLimited))
      }
      if result == .accountAccess {
        #expect(model.server.state?.loads[.refresh] == .failed(.accountAccess))
      }
    }
    if result == .empty { #expect(model.server.rows.isEmpty && !model.library.rows.isEmpty) }
    if result == .lateOldQuery {
      model.submit("SYNTHETIC newer", owner: s.base.owner)
      model.serverChanged(generation: generation, owner: s.base.owner)
      #expect(model.source == .server && model.serverQuery?.filter == "SYNTHETIC newer")
    }
    model.submit("", owner: s.base.owner)
    #expect(model.source == .library && model.serverQuery == nil && !model.library.rows.isEmpty)
    model.stop()
    #expect(model.submitted.isEmpty && model.source == .library)
  }
}
