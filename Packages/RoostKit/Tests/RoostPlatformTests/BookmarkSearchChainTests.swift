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
    case nonempty, emptyWithLocalMatches, emptyWithoutLocalMatches, offline, serverError, cancel,
      lateOldQuery, rateLimited, accountAccess
  }
  func wait(_ test: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(15))
    while !test() {
      guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
      try await Task.sleep(for: .milliseconds(2))
    }
  }
  private func tweetWithText(
    _ id: String, author: String, text: String, entities: JSONValue? = nil
  ) -> JSONValue {
    var legacy: [String: JSONValue] = [
      "id_str": .string(id), "user_id_str": .string(author), "conversation_id_str": .string(id),
      "full_text": .string(text),
    ]
    if let entities { legacy["entities"] = entities }
    return .object([
      "__typename": .string("Tweet"), "rest_id": .string(id),
      "core": .object(["user_results": .object(["result": ProfileTimelineWire.user(author)])]),
      "legacy": .object(legacy),
    ])
  }
  private func emptyBookmarkSearchWithCursors() -> JSONValue {
    let cursors: [JSONValue] = [
      .object([
        "entryId": .string("cursor-top-empty"), "sortIndex": .string("999"),
        "content": .object([
          "__typename": .string("TimelineTimelineCursor"),
          "entryType": .string("TimelineTimelineCursor"), "cursorType": .string("Top"),
          "value": .string("top-empty-cursor"),
        ]),
      ]),
      .object([
        "entryId": .string("cursor-bottom-empty"), "sortIndex": .string("1"),
        "content": .object([
          "__typename": .string("TimelineTimelineCursor"),
          "entryType": .string("TimelineTimelineCursor"), "cursorType": .string("Bottom"),
          "value": .string("bottom-empty-cursor"),
        ]),
      ]),
    ]
    return .object([
      "data": .object([
        "search_by_raw_query": .object([
          "bookmarks_search_timeline": .object([
            "timeline": .object([
              "instructions": .array([
                .object(["type": .string("TimelineClearCache")]),
                .object(["type": .string("TimelineAddEntries"), "entries": .array(cursors)]),
              ])
            ])
          ])
        ])
      ])
    ])
  }
  @Test(arguments: Result.allCases)
  func serverAndLocalSourcesFollowTheRealReaderPipeline(_ result: Result) async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let isEmptyResult = result == .emptyWithLocalMatches || result == .emptyWithoutLocalMatches
    let transport = SearchShapeTransport(
      SearchReadShapeTests.wire(.bookmarks, isEmptyResult ? .empty : .valid, owner: s.base.owner)
    )
    let context = try postActionContext(s.base.accounts, transport: transport, maximumRequests: 100)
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
    let term = result == .emptyWithoutLocalMatches ? "SYNTHETIC-absent" : "SYNTHETIC"
    model.submit(term, owner: s.base.owner)
    let generation = model.generation
    let query = try #require(model.serverQuery)
    model.server.start(query: query, account: s.base.owner, reader: reader, exposureActive: false)
    try await wait {
      if model.server.phase == .failed { return true }
      guard model.server.phase == .ready, !model.server.awaitingRefresh,
        let load = model.server.state?.loads[.refresh]
      else {
        return false
      }
      if case .loading = load { return false }
      return true
    }
    let requestsBeforeResolve = await transport.requests.count
    model.serverChanged(generation: generation, owner: s.base.owner)
    if result == .offline || result == .serverError {
      #expect(model.source == .localFallback && model.library.localSearchText == term)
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
    } else if result == .emptyWithLocalMatches {
      #expect(model.source == .localAfterEmpty && model.library.localSearchText == term)
      try await wait { model.library.rows.count == 1 }
      #expect(await transport.requests.count == requestsBeforeResolve)
      await transport.replace(SearchReadShapeTests.wire(.bookmarks, .valid, owner: s.base.owner))
      model.submit("SYNTHETIC retry", owner: s.base.owner)
      let current = model.generation
      model.server.start(
        query: try #require(model.serverQuery), account: s.base.owner, reader: reader,
        exposureActive: false)
      try await wait { !model.server.rows.isEmpty && !model.server.awaitingRefresh }
      model.serverChanged(generation: current, owner: s.base.owner)
      #expect(model.source == .server && model.library.localSearchText.isEmpty)
    } else {
      #expect(model.source == .server)
      #expect(model.library.localSearchText.isEmpty)
      if result == .rateLimited {
        #expect(model.server.state?.loads[.refresh] == .failed(.rateLimited))
      }
      if result == .accountAccess {
        #expect(model.server.state?.loads[.refresh] == .failed(.accountAccess))
      }
      if result == .emptyWithoutLocalMatches {
        #expect(model.server.rows.isEmpty && !model.library.rows.isEmpty)
        #expect(await transport.requests.count == requestsBeforeResolve)
      }
    }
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

  @Test func chinesePhraseEmptyServerFallsBackToLoadedBookmarksWithoutExtraRequests() async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let transport = SearchShapeTransport(emptyBookmarkSearchWithCursors())
    let context = try postActionContext(s.base.accounts, transport: transport, maximumRequests: 100)
    let source = LiveTimelineDataSource(context: context, catalog: ReviewedTimelineCatalog())
    let reader = TimelineReader(
      store: TimelineStore(observations: context.observations),
      cache: try TimelineFileCache(root: s.base.root), source: source)
    let model = BookmarkSearchModel(owner: s.base.owner)
    let baseQuery = QueryIdentity(account: s.base.owner.id, timeline: .bookmarks)
    let rawText = "今天整理了中文架构笔记，包含关键结论\n延伸阅读 https://t.co/arch @swift_dev"
    let urlStart = rawText.unicodeScalars.distance(
      from: rawText.unicodeScalars.startIndex,
      to: rawText.range(of: "https://t.co/arch")!.lowerBound.samePosition(
        in: rawText.unicodeScalars)!)
    let urlEnd = urlStart + "https://t.co/arch".unicodeScalars.count
    let chineseTweet = tweetWithText(
      "SYNTHETIC-zh-1", author: "SYNTHETIC-author-zh",
      text: rawText,
      entities: .object([
        "urls": .array([
          .object([
            "url": .string("https://t.co/arch"),
            "expanded_url": .string("https://example.com/arch"),
            "display_url": .string("example.com/arch"),
            "indices": .array([.integer(Int64(urlStart)), .integer(Int64(urlEnd))]),
          ])
        ])
      ]))
    let unrelatedTweet = tweetWithText(
      "SYNTHETIC-zh-2", author: "SYNTHETIC-author-other",
      text: "另一条完全不相关的日常记录")
    let entries = [
      ProfileTimelineWire.entry("SYNTHETIC-zh-entry-1", tweet: chineseTweet),
      ProfileTimelineWire.entry("SYNTHETIC-zh-entry-2", tweet: unrelatedTweet),
    ]
    let timeline = try #require(
      ProfileTimelineWire.page(entries).at(["user", "result", "timeline", "timeline"]))
    await transport.replace(
      .object(["data": .object(["bookmark_timeline_v2": .object(["timeline": timeline])])]),
      operation: "Bookmarks")
    model.library.start(
      query: baseQuery, account: s.base.owner, reader: reader, exposureActive: false)
    try await wait { model.library.localSearchRows.count == 2 }

    // Real empty X response (with top/bottom cursors) + matching Chinese phrase from visible body.
    model.submit("中文架构笔记,包含关键结论\u{3000}example.com/arch", owner: s.base.owner)
    let firstGeneration = model.generation
    model.server.start(
      query: try #require(model.serverQuery), account: s.base.owner, reader: reader,
      exposureActive: false)
    try await wait {
      model.server.phase == .ready && !model.server.awaitingRefresh
        && model.server.state?.lastRefresh != nil
    }
    let searchRequests = await transport.requests.filter {
      $0.url?.lastPathComponent == "BookmarkSearchTimeline"
    }.count
    #expect(searchRequests == 1)

    model.serverChanged(generation: firstGeneration, owner: s.base.owner)
    #expect(model.source == .localAfterEmpty)
    try await wait { model.library.rows.map(\.id.entryID) == ["SYNTHETIC-zh-entry-1"] }
    let searchRequestsAfterFallback = await transport.requests.filter {
      $0.url?.lastPathComponent == "BookmarkSearchTimeline"
    }.count
    #expect(searchRequestsAfterFallback == 1)

    // Unmatched Chinese phrase stays on server empty state without switching to local.
    model.submit("本机也没有的中文短语", owner: s.base.owner)
    let secondGeneration = model.generation
    model.server.start(
      query: try #require(model.serverQuery), account: s.base.owner, reader: reader,
      exposureActive: false)
    try await wait {
      model.server.phase == .ready && !model.server.awaitingRefresh
        && model.server.state?.lastRefresh != nil
    }
    model.serverChanged(generation: secondGeneration, owner: s.base.owner)
    #expect(model.source == .server && model.server.rows.isEmpty)
    #expect(model.library.localSearchText.isEmpty)

    // Wrong account cannot mutate state; ending search restores full loaded bookmarks.
    let otherAccount = AccountRef(id: AccountID(userID: "other-account"), sessionGeneration: 1)
    model.submit("中文架构笔记", owner: otherAccount)
    #expect(model.submitted == "本机也没有的中文短语")

    model.submit("", owner: s.base.owner)
    #expect(model.source == .library && model.submitted.isEmpty)
    try await wait { model.library.rows.count == 2 }
    model.stop()
  }

  @Test func locallyFilteredServerResultsStayServerInsteadOfLocalEmptyFallback() async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let transport = SearchShapeTransport(
      SearchReadShapeTests.wire(.bookmarks, .valid, owner: s.base.owner))
    let context = try postActionContext(s.base.accounts, transport: transport, maximumRequests: 100)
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
    try await wait { !model.library.localSearchRows.isEmpty }

    // Server returns a valid post, but a local keyword filter hides it from `server.rows`.
    let hideAll = TimelineFilters(
      account: s.base.owner.id, revision: 1, rules: .empty, settled: true,
      feedKeywords: try KeywordFilterList(text: "SYNTHETIC").makeMatcher())
    model.submit("SYNTHETIC", owner: s.base.owner)
    let generation = model.generation
    model.server.start(
      query: try #require(model.serverQuery), account: s.base.owner, reader: reader,
      exposureActive: false, filters: hideAll)
    try await wait {
      model.server.phase == .ready && !model.server.awaitingRefresh
        && model.server.state?.lastRefresh != nil
    }
    #expect(model.server.rows.isEmpty)
    #expect(model.server.state?.entries.isEmpty == false)
    model.serverChanged(generation: generation, owner: s.base.owner)
    #expect(model.source == .server && model.library.localSearchText.isEmpty)
    model.stop()
  }
}
