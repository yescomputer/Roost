import Foundation
import Observation
import RoostDomain
import RoostIdentity
import Synchronization
import Testing

@testable import RoostUI

/// Equivalence and edge-case coverage for precomputed window-gap facts, lazy published-reply
/// visibility checks, and compact detail-replies empty-state facts.
struct DetailTimelineFactsTests {
  private let owner = AccountRef(id: AccountID(userID: "detail-reader"), sessionGeneration: 1)

  private func snapshot(
    _ timeline: TimelineKind, owner: String? = nil, child: String? = nil
  ) async throws -> TimelineSnapshot {
    let store = TimelineStore()
    let query = QueryIdentity(
      account: self.owner.id, timeline: timeline, owner: owner, child: child)
    let binding = try await store.bind(slotID: UUID(), query: query, account: self.owner)
    return try await store.snapshot(binding)
  }

  private func post(
    _ id: String?,
    parent: String? = nil,
    hidden: Bool = false,
    replies: Int? = 2,
    available: Bool = true,
    text: String? = nil
  ) -> PostRowModel {
    var value = PostRowModel(
      id: id.map { PostIdentity(postID: $0) },
      owner: owner,
      revision: 1,
      author: nil,
      text: AttributedString(text ?? id ?? "anonymous"),
      createdAt: nil,
      counts: replies.map { [.replies: $0] } ?? [:],
      media: [],
      quote: nil,
      repostedBy: nil,
      article: nil,
      available: available)
    value.replyTo = parent.map { PostIdentity(postID: $0) }
    if hidden {
      value.filtered = FilterNotice(rule: "Local", source: "text", summary: "Local")
    }
    return value
  }

  private func row(
    _ entry: String,
    query: QueryIdentity,
    posts: [PostRowModel],
    childIDs: [String]? = nil,
    windowGaps: Set<String> = []
  ) -> TimelineEntryRow {
    let ids = childIDs ?? posts.indices.map { posts.count == 1 ? entry : "\(entry)-\($0)" }
    let children = zip(ids, posts).map { childID, post in
      TimelineChildRow(id: childID, content: .post(post))
    }
    return TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: entry),
      pinned: false,
      children: children,
      occurrences: [],
      windowGaps: windowGaps)
  }

  private func prepare(
    _ snapshot: TimelineSnapshot, rows: [TimelineEntryRow], searchText: String = ""
  ) async throws -> TimelinePresentation {
    try await TimelinePresentation.prepare(
      TimelinePresentationInput(
        snapshot: snapshot,
        rawRows: rows,
        previousRows: [],
        previousLocalRows: [],
        previousState: snapshot.state,
        newPostEntries: [],
        noticeDismissed: false,
        options: .init(),
        searchText: searchText))
  }

  /// Reference implementation matching the original full-scan `DetailRepliesEmptyState.resolve`.
  private func referenceResolve(
    focal: PostIdentity,
    posts: [PostRowModel],
    fresh: Bool,
    loading: Bool,
    failed: Bool,
    incomplete: Bool,
    revealed: Set<String>,
    hiddenReplies: Bool
  ) -> DetailRepliesEmptyState? {
    guard fresh, !loading, !failed,
      let focus = posts.first(where: { $0.id == focal }), focus.available
    else { return nil }
    let indexed = posts.reduce(into: [PostIdentity: PostRowModel]()) {
      if let id = $1.id { $0[id] = $1 }
    }
    var ancestors: Set<PostIdentity> = [focal]
    var parent = focus.replyTo
    while let id = parent, ancestors.insert(id).inserted { parent = indexed[id]?.replyTo }
    if hiddenReplies, let index = posts.firstIndex(where: { $0.id == focal }) {
      ancestors.formUnion(posts.prefix(index).compactMap(\.id))
    }
    if posts.contains(where: {
      $0.available && $0.id.map { !ancestors.contains($0) } == true
        && ($0.filtered == nil || $0.id.map { revealed.contains($0.postID) } == true)
    }) {
      return nil
    }
    if posts.contains(where: {
      $0.available && $0.id.map { !ancestors.contains($0) } == true && $0.replyTo == nil
    }) {
      return nil
    }
    let children = posts.reduce(into: [PostIdentity: [PostRowModel]]()) {
      if let parent = $1.replyTo { $0[parent, default: []].append($1) }
    }
    var queue = [focal]
    var seen: Set<PostIdentity> = [focal]
    var offset = 0
    var hidden = false
    while offset < queue.count {
      for post in children[queue[offset]] ?? [] {
        guard let id = post.id, seen.insert(id).inserted else { continue }
        queue.append(id)
        guard post.available else { continue }
        if post.filtered != nil && !revealed.contains(id.postID) {
          hidden = true
        } else {
          return nil
        }
      }
      offset += 1
    }
    if hidden || hiddenReplies { return .filtered }
    if incomplete { return .partial }
    let unavailable = posts.contains {
      !$0.available && $0.id.map { !ancestors.contains($0) } == true
    }
    return focus.counts[.replies] == 0 && !unavailable ? .noReplies : .notReturned
  }

  private func assertEquivalent(
    focal: PostIdentity,
    posts: [PostRowModel],
    rows: [TimelineEntryRow]? = nil,
    revealedSets: [Set<String>]
  ) {
    let fromPosts = DetailRepliesEmptyState.Facts(focal: focal, posts: posts)
    let fromRows = rows.map { DetailRepliesEmptyState.Facts(focal: focal, rows: $0) }
    if let fromRows {
      #expect(fromRows == fromPosts)
    }
    for fresh in [false, true] {
      for loading in [false, true] {
        for failed in [false, true] {
          for incomplete in [false, true] {
            for hiddenReplies in [false, true] {
              for revealed in revealedSets {
                let expected = referenceResolve(
                  focal: focal, posts: posts, fresh: fresh, loading: loading, failed: failed,
                  incomplete: incomplete, revealed: revealed, hiddenReplies: hiddenReplies)
                let viaFacts = fromPosts.resolve(
                  fresh: fresh, loading: loading, failed: failed, incomplete: incomplete,
                  revealed: revealed, hiddenReplies: hiddenReplies)
                let viaDirect = DetailRepliesEmptyState.resolve(
                  focal: focal, posts: posts, fresh: fresh, loading: loading, failed: failed,
                  incomplete: incomplete, revealed: revealed, hiddenReplies: hiddenReplies)
                #expect(viaFacts == expected)
                #expect(viaDirect == expected)
                if let fromRows {
                  let viaRowFacts = fromRows.resolve(
                    fresh: fresh, loading: loading, failed: failed, incomplete: incomplete,
                    revealed: revealed, hiddenReplies: hiddenReplies)
                  #expect(viaRowFacts == expected)
                }
              }
            }
          }
        }
      }
    }
  }

  @Test func windowGapFactsMatchVisibleRowsAndRespectHiddenRowsAndLocalSearch() async throws {
    let home = try await snapshot(.home)
    let homeQuery = home.binding.query
    let withGap = [
      row("a", query: homeQuery, posts: [post("1")], windowGaps: ["a"]),
      row("b", query: homeQuery, posts: [post("2")]),
    ]
    let preparedWithGap = try await prepare(home, rows: withGap)
    #expect(preparedWithGap.facts.hasVisibleWindowGap)
    #expect(preparedWithGap.facts.detailRepliesEmptyState == nil)
    #expect(
      !TimelinePageView.offersWindowNavigationFallback(
        windowWasTrimmed: true, facts: preparedWithGap.facts))

    // A stale gap ID that matches no child in the row must not suppress the fallback.
    let staleGap = [row("a", query: homeQuery, posts: [post("1")], windowGaps: ["missing-child"])]
    let preparedStaleGap = try await prepare(home, rows: staleGap)
    #expect(!preparedStaleGap.facts.hasVisibleWindowGap)
    #expect(
      TimelinePageView.offersWindowNavigationFallback(
        windowWasTrimmed: true, facts: preparedStaleGap.facts))
    #expect(
      !TimelinePageView.offersWindowNavigationFallback(
        windowWasTrimmed: false, facts: preparedStaleGap.facts))

    // Suppressed/hidden rows use empty TimelinePageFacts and keep fallback when trimmed.
    #expect(
      TimelinePageView.offersWindowNavigationFallback(
        windowWasTrimmed: true, facts: TimelinePageFacts()))
    #expect(
      !TimelinePageView.offersWindowNavigationFallback(
        windowWasTrimmed: false, facts: TimelinePageFacts()))

    // Bookmarks (root) and community mount `localSearchRows` as `View.rows` even while searching.
    for timeline in [TimelineKind.bookmarks, .community] {
      let localSnapshot = try await snapshot(timeline, owner: timeline == .community ? "c1" : nil)
      let query = localSnapshot.binding.query
      let rows = [
        row("gap-row", query: query, posts: [post("g", text: "Alpha")], windowGaps: ["gap-row"]),
        row("match-row", query: query, posts: [post("m", text: "Beta")]),
      ]
      let searched = try await prepare(localSnapshot, rows: rows, searchText: "Beta")
      #expect(searched.rows.map(\.id.entryID) == ["match-row"])
      #expect(searched.localSearchRows.count == 2)
      #expect(searched.facts.hasVisibleWindowGap)
      #expect(searched.facts.detailRepliesEmptyState == nil)
      #expect(
        !TimelinePageView.offersWindowNavigationFallback(
          windowWasTrimmed: true, facts: searched.facts))
    }

    // Server-backed bookmark search (`child == "search"`) does not use `localSearchRows`.
    let bookmarkSearch = try await snapshot(.bookmarks, child: "search")
    let searchQuery = bookmarkSearch.binding.query
    let searchRows = [
      row(
        "gap-row", query: searchQuery, posts: [post("g", text: "Alpha")], windowGaps: ["gap-row"]),
      row("match-row", query: searchQuery, posts: [post("m", text: "Beta")]),
    ]
    let filteredBookmarkSearch = try await prepare(
      bookmarkSearch, rows: searchRows, searchText: "Beta")
    #expect(filteredBookmarkSearch.rows.map(\.id.entryID) == ["match-row"])
    #expect(!filteredBookmarkSearch.facts.hasVisibleWindowGap)
  }

  @Test @MainActor func originalWindowGapTracksRefreshWithUnchangedSearchResults() async throws {
    for timeline in [TimelineKind.bookmarks, .community] {
      let snapshot = try await snapshot(timeline, owner: timeline == .community ? "c1" : nil)
      let query = snapshot.binding.query
      let model = TimelinePageModel()
      model.input = query
      model.owner = owner
      model.binding = snapshot.binding
      let match = row("matched", query: query, posts: [post("one", text: "Beta")])
      let other = post("two", text: "Alpha")
      var previous = try await prepare(snapshot, rows: [match], searchText: "Beta")
      model.install(previous, snapshot: snapshot)
      for showGap in [true, false] {
        let nonmatch = row(
          "other", query: query, posts: [other], windowGaps: showGap ? ["other"] : [])
        let next = try await TimelinePresentation.prepare(
          TimelinePresentationInput(
            snapshot: snapshot, rawRows: [match, nonmatch], previousRows: previous.rows,
            previousLocalRows: previous.localSearchRows, previousState: snapshot.state,
            newPostEntries: [], noticeDismissed: false, options: .init(), searchText: "Beta",
            previousRowVersions: previous.rowVersions,
            previousLocalRowVersions: previous.localRowVersions))
        #expect(!next.rowsChanged && next.localRowsChanged)
        let signaled = Mutex(false)
        withObservationTracking {
          _ = model.facts.hasVisibleWindowGap
        } onChange: {
          signaled.withLock { $0 = true }
        }
        model.install(next, snapshot: snapshot)
        #expect(signaled.withLock { $0 })
        #expect(model.facts.hasVisibleWindowGap == showGap)
        #expect(model.rows == [match])
        previous = next
      }
      model.stop()
    }
  }

  @Test @MainActor func publishedReplyChecksTargetBeforeScanningRows() {
    let updates = PostManagementUpdates()
    updates.retain([owner])
    let root = PostIdentity(postID: "root")
    let other = PostIdentity(postID: "other")
    let reply = PostIdentity(postID: "reply")
    let rootQuery = QueryIdentity(account: owner.id, timeline: .post, owner: root.postID)
    let otherQuery = QueryIdentity(account: owner.id, timeline: .post, owner: other.postID)
    let homeQuery = QueryIdentity(account: owner.id, timeline: .home)

    // Without a published reply for this post, the visibility closure is never invoked.
    var visibilityChecks = 0
    #expect(
      updates.publishedReply(for: rootQuery, owner: owner) { _ in
        visibilityChecks += 1
        return false
      } == nil)
    #expect(visibilityChecks == 0)

    // Publishing on another post still skips scanning this post's rows.
    updates.published(reply, target: .reply(other), owner: owner)
    #expect(
      updates.publishedReply(for: rootQuery, owner: owner) { _ in
        visibilityChecks += 1
        return false
      } == nil)
    #expect(
      updates.publishedReply(for: homeQuery, owner: owner) { _ in
        visibilityChecks += 1
        return false
      } == nil)
    #expect(visibilityChecks == 0)

    // Wrong account or expired session also skips scanning.
    let otherAccount = AccountRef(id: AccountID(userID: "someone-else"), sessionGeneration: 1)
    let staleSession = AccountRef(id: owner.id, sessionGeneration: 99)
    #expect(
      updates.publishedReply(for: otherQuery, owner: otherAccount) { _ in
        visibilityChecks += 1
        return false
      } == nil)
    #expect(
      updates.publishedReply(for: otherQuery, owner: staleSession) { _ in
        visibilityChecks += 1
        return false
      } == nil)
    #expect(visibilityChecks == 0)

    // Once published for `root`, visibility checks only the published reply ID with no Set needed.
    updates.published(reply, target: .reply(root), owner: owner)
    let emptyRows: [TimelineEntryRow] = []
    let unavailableRows = [
      row(
        "r1", query: rootQuery, posts: [post(reply.postID, parent: root.postID, available: false)])
    ]
    let moduleWithAvailableDuplicate = [
      row(
        "m1", query: rootQuery,
        posts: [
          post(reply.postID, parent: root.postID, available: false),
          post(reply.postID, parent: root.postID, available: true),
        ])
    ]

    #expect(
      updates.publishedReply(for: rootQuery, owner: owner) {
        visibilityChecks += 1
        return TimelinePageView.containsAvailablePost($0, in: emptyRows)
      } == reply)
    #expect(visibilityChecks == 1)
    #expect(
      updates.publishedReply(for: rootQuery, owner: owner) {
        TimelinePageView.containsAvailablePost($0, in: unavailableRows)
      } == reply)
    #expect(
      updates.publishedReply(for: rootQuery, owner: owner) {
        TimelinePageView.containsAvailablePost($0, in: moduleWithAvailableDuplicate)
      } == nil)
  }

  @Test func detailRepliesFactsMatchReferenceAcrossEdgeCases() {
    let focal = PostIdentity(postID: "focus")

    // 1. Missing focal or first focal unavailable (even with a later available duplicate).
    let missingFocus = [post("other", parent: "root")]
    let unavailableFirstFocus = [
      post("focus", replies: 0, available: false),
      post("focus", replies: 0),
    ]
    for posts in [missingFocus, unavailableFirstFocus] {
      let facts = DetailRepliesEmptyState.Facts(focal: focal, posts: posts)
      #expect(!facts.canBeEmpty)
      assertEquivalent(focal: focal, posts: posts, revealedSets: [[], ["focus"], ["other"]])
    }

    // 2. Duplicate focal IDs: first focal's replyTo and reply count govern.
    let duplicateFocal = [
      post("root", replies: 1),
      post("focus", parent: "root", replies: 0),
      post("focus", parent: "other", replies: 9),
    ]
    assertEquivalent(focal: focal, posts: duplicateFocal, revealedSets: [[], ["root"], ["focus"]])

    // 3. Duplicate non-focal IDs with overwritten replyTo (to nil) and before/after focal placement.
    let duplicateOverwrittenParent = [
      post("a", parent: "root"),
      post("a", parent: nil),
      post("focus", parent: "a", replies: 0),
    ]
    assertEquivalent(
      focal: focal, posts: duplicateOverwrittenParent, revealedSets: [[], ["a"], ["root"]])

    let duplicatePrefixAndReply = [
      post("dup", parent: "external", hidden: false),
      post("focus", parent: nil, replies: 0),
      post("dup", parent: "focus", hidden: true),
    ]
    assertEquivalent(
      focal: focal, posts: duplicatePrefixAndReply, revealedSets: [[], ["dup"]])

    // 4. Duplicate child IDs under focal: first child's availability/filter governs BFS seen-set.
    let duplicateChildrenUnderFocal = [
      post("dup", parent: nil, available: false),
      post("focus", parent: nil, replies: 0),
      post("dup", parent: "focus", available: false),
      post("dup", parent: "focus", hidden: true, available: true),
    ]
    assertEquivalent(
      focal: focal, posts: duplicateChildrenUnderFocal, revealedSets: [[], ["dup"]])

    // 5. Broken chains: disconnected filtered reply vs disconnected visible reply vs nil replyTo.
    let disconnectedFiltered = [
      post("focus", replies: 0),
      post("orphan-filtered", parent: "missing-parent", hidden: true),
    ]
    assertEquivalent(
      focal: focal, posts: disconnectedFiltered, revealedSets: [[], ["orphan-filtered"]])

    let disconnectedVisible = [
      post("focus", replies: 0),
      post("orphan-visible", parent: "missing-parent", hidden: false),
    ]
    assertEquivalent(
      focal: focal, posts: disconnectedVisible, revealedSets: [[], ["orphan-visible"]])

    let missingRelationship = [
      post("focus", replies: 0),
      post("unknown-rel", parent: nil, hidden: true),
    ]
    assertEquivalent(
      focal: focal, posts: missingRelationship, revealedSets: [[], ["unknown-rel"]])

    // 6. Cycles: self-loop, unfiltered cycle back to focal, and filtered/unavailable cycle.
    let selfLoop = [post("focus", parent: "focus", replies: 0)]
    assertEquivalent(focal: focal, posts: selfLoop, revealedSets: [[], ["focus"]])

    let unfilteredCycle = [
      post("a", parent: "b"),
      post("b", parent: "focus"),
      post("focus", parent: "a", replies: 0),
    ]
    assertEquivalent(focal: focal, posts: unfilteredCycle, revealedSets: [[], ["a"], ["b"]])

    let filteredCycle = [
      post("a", parent: "b", hidden: true),
      post("b", parent: "focus", available: false),
      post("focus", parent: "a", replies: 0),
    ]
    assertEquivalent(
      focal: focal, posts: filteredCycle, revealedSets: [[], ["a"], ["b"], ["a", "b"]])

    // 7. Hidden prefix context without replyTo links and nil-ID posts.
    let hiddenPrefixContext = [
      post(nil, parent: nil),
      post("prefix-unlinked", parent: nil, hidden: false),
      post("focus", parent: nil, replies: 0),
    ]
    assertEquivalent(
      focal: focal, posts: hiddenPrefixContext, revealedSets: [[], ["prefix-unlinked"]])

    let filteredPrefixContext = [
      post("prefix-filtered", parent: "missing", hidden: true),
      post("focus", parent: nil, replies: 0),
    ]
    assertEquivalent(
      focal: focal, posts: filteredPrefixContext, revealedSets: [[], ["prefix-filtered"]])

    let unavailablePrefixContext = [
      post("prefix-gone", parent: nil, available: false),
      post("focus", parent: nil, replies: 0),
    ]
    assertEquivalent(
      focal: focal, posts: unavailablePrefixContext, revealedSets: [[], ["prefix-gone"]])

    // 8. Reply counts, unavailable non-ancestors, unavailable ancestors, and bridged descendants.
    let unavailableAncestor = [
      post("root", available: false),
      post("focus", parent: "root", replies: 0),
    ]
    assertEquivalent(focal: focal, posts: unavailableAncestor, revealedSets: [[]])

    let nilReplyCount = [post("focus", replies: nil)]
    assertEquivalent(focal: focal, posts: nilReplyCount, revealedSets: [[]])

    let unavailableReply = [
      post("focus", replies: 0),
      post("deleted-reply", parent: "focus", available: false),
    ]
    assertEquivalent(focal: focal, posts: unavailableReply, revealedSets: [[]])

    let bridgedFilteredDescendant = [
      post("focus", replies: 0),
      post("tombstone", parent: "focus", available: false),
      post("nested-hidden", parent: "tombstone", hidden: true),
    ]
    assertEquivalent(
      focal: focal, posts: bridgedFilteredDescendant, revealedSets: [[], ["nested-hidden"]])

    let filteredAncestor = [
      post("root", hidden: true),
      post("focus", parent: "root", replies: 0),
    ]
    assertEquivalent(focal: focal, posts: filteredAncestor, revealedSets: [[], ["root"]])
  }

  @Test func preparedDetailFactsStayCompactForVisibleRepliesAndUpdateLiveForDeepChains()
    async throws
  {
    let detail = try await snapshot(.post, owner: "focus")
    let query = detail.binding.query

    // Normal detail page with visible replies skips empty-state resolution on body passes.
    let withReplies = [
      row("e-focus", query: query, posts: [post("focus", replies: 1)]),
      row("e-reply", query: query, posts: [post("r1", parent: "focus")]),
    ]
    let preparedWithReplies = try await prepare(detail, rows: withReplies)
    #expect(preparedWithReplies.facts.detailRepliesEmptyState == nil)

    // Deep ancestor chain (300 posts, no replies) resolves live across dynamic flags without
    // rescanning rows or rebuilding the graph.
    var deepPosts: [PostRowModel] = []
    deepPosts.reserveCapacity(300)
    var deepRows: [TimelineEntryRow] = []
    deepRows.reserveCapacity(300)
    var previousID: String?
    for idx in 0..<299 {
      let id = "anc-\(idx)"
      let model = post(id, parent: previousID, replies: 1)
      deepPosts.append(model)
      deepRows.append(row("e-\(idx)", query: query, posts: [model]))
      previousID = id
    }
    let focusPost = post("focus", parent: previousID, replies: 0)
    deepPosts.append(focusPost)
    deepRows.append(row("e-focus", query: query, posts: [focusPost]))

    let preparedDeep = try await prepare(detail, rows: deepRows)
    let deepFacts = try #require(preparedDeep.facts.detailRepliesEmptyState)
    #expect(deepFacts.canBeEmpty)
    #expect(
      deepFacts.resolve(
        fresh: false, loading: false, failed: false, incomplete: false, revealed: []) == nil)
    #expect(
      deepFacts.resolve(
        fresh: true, loading: true, failed: false, incomplete: false, revealed: []) == nil)
    #expect(
      deepFacts.resolve(
        fresh: true, loading: false, failed: true, incomplete: false, revealed: []) == nil)
    #expect(
      deepFacts.resolve(
        fresh: true, loading: false, failed: false, incomplete: true, revealed: []) == .partial)
    #expect(
      deepFacts.resolve(
        fresh: true, loading: false, failed: false, incomplete: false, revealed: []) == .noReplies)
    #expect(
      deepFacts.resolve(
        fresh: true, loading: false, failed: false, incomplete: false, revealed: [],
        hiddenReplies: true) == .filtered)

    assertEquivalent(
      focal: PostIdentity(postID: "focus"),
      posts: deepPosts,
      rows: deepRows,
      revealedSets: [[], ["anc-0"], ["focus"]])

    // Filtered reply prepared in a module updates immediately when manually revealed.
    let moduleRows = [
      row("e-focus", query: query, posts: [post("focus", replies: 1)]),
      row(
        "e-module", query: query,
        posts: [
          post("hidden-1", parent: "focus", hidden: true),
          post("hidden-2", parent: "hidden-1", hidden: true),
        ]),
    ]
    let preparedFiltered = try await prepare(detail, rows: moduleRows)
    let filteredFacts = try #require(preparedFiltered.facts.detailRepliesEmptyState)
    #expect(
      filteredFacts.resolve(
        fresh: true, loading: false, failed: false, incomplete: false, revealed: []) == .filtered)
    #expect(
      filteredFacts.resolve(
        fresh: true, loading: false, failed: false, incomplete: false, revealed: ["hidden-2"])
        == nil)
    #expect(
      filteredFacts.resolve(
        fresh: true, loading: false, failed: false, incomplete: false, revealed: ["hidden-1"])
        == nil)
  }
}
