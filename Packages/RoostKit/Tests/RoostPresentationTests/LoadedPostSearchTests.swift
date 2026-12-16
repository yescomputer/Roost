import Foundation
import RoostApplication
import RoostIdentity
import RoostPersistence
import RoostTestSupport
import RoostText
import Testing

@testable import RoostDomain
@testable import RoostUI

struct LoadedPostSearchTests {
  private let owner = AccountRef(id: AccountID(userID: "search-owner"), sessionGeneration: 1)

  private func snapshot(
    _ timeline: TimelineKind, owner: String? = nil, account: AccountRef? = nil
  ) async throws -> TimelineSnapshot {
    try await emptySnapshot(timeline, owner: owner, account: account ?? self.owner)
  }

  private func makePost(
    id: String, text: String? = "Café 中文", authorName: String? = "Fixture Author",
    username: String? = "fixture", articleTitle: String? = nil, available: Bool = true,
    revision: UInt64 = 1, account: AccountRef? = nil, isRepost: Bool = false
  ) -> PostRowModel {
    let author = authorName.map {
      UserRowModel(
        id: UserIdentity(userID: "author-\(id)"), name: $0, username: username,
        avatar: nil, bio: nil, followers: nil, following: nil, available: true)
    }
    let article = articleTitle.map {
      ArticlePreview(id: "article-\(id)", title: $0, preview: "preview")
    }
    return PostRowModel(
      id: PostIdentity(postID: id), owner: account ?? owner, revision: revision, author: author,
      text: text.map(AttributedString.init), createdAt: nil, counts: [:], media: [], quote: nil,
      repostedBy: nil, article: article, available: available, isRepost: isRepost)
  }

  private func post(in row: TimelineEntryRow, childIndex: Int = 0) -> PostRowModel? {
    guard row.children.indices.contains(childIndex),
      case .post(let post) = row.children[childIndex].content
    else { return nil }
    return post
  }

  @Test func normalizationPreservesNFCFoldingWhitespaceAndGraphemeBoundaries() {
    let query = QueryIdentity(account: owner.id, timeline: .community, owner: "c")
    let rows = [
      makeRow(
        entry: "latin-nfc", query: query,
        post: makePost(
          id: "p1", text: "Café Straße 日誌 详细阅读。 250", authorName: "Álice",
          username: "alice_dev", articleTitle: "Résumé Guide")),
      makeRow(
        entry: "latin-nfd", query: query,
        post: makePost(id: "p2", text: "Cafe\u{0301} か\u{3099}っこう \u{1100}\u{1161}나다")),
      makeRow(
        entry: "emoji-zwj", query: query,
        post: makePost(
          id: "p3", text: "👨‍👩‍👧 🇺🇸🇯🇵 line\r\nbreak", authorName: nil, username: nil)),
      makeRow(
        entry: "emoji-separate", query: query,
        post: makePost(
          id: "p4", text: "👨‍👩‍👧 👨", authorName: nil, username: nil)),
      makeRow(
        entry: "author-article-only", query: query,
        post: makePost(
          id: "p5", text: nil, authorName: "Roost Team", username: "roost_app",
          articleTitle: "Release Notes")),
      makeRow(
        entry: "unavailable", query: query,
        post: makePost(id: "p6", text: "Café 250", available: false)),
    ]

    // Case, diacritic, ligature/ß folding, CJK, and mixed Unicode whitespace tokenization.
    #expect(
      LoadedPostSearch.filter(rows, text: "  CAFE\u{3000}strasse\t详细\n250  ").map(\.id.entryID)
        == ["latin-nfc"])
    // Author name, username, and article title remain searchable and preserve whitespace boundaries.
    #expect(
      LoadedPostSearch.filter(rows, text: "alice alice_dev resume guide").map(\.id.entryID)
        == ["latin-nfc"])
    #expect(
      LoadedPostSearch.filter(rows, text: "roost team roost_app release notes").map(\.id.entryID)
        == ["author-article-only"])
    #expect(LoadedPostSearch.filter(rows, text: "teamroost_app").isEmpty)
    // Repeated terms match identically.
    #expect(
      LoadedPostSearch.filter(rows, text: "cafe CAFE café 250 250").map(\.id.entryID)
        == ["latin-nfc"])
    // NFD/NFC Latin, Japanese dakuten, and Korean Hangul Jamo equivalence.
    #expect(
      LoadedPostSearch.filter(rows, text: "café がっこう 가나다").map(\.id.entryID)
        == ["latin-nfd"])
    #expect(
      LoadedPostSearch.filter(rows, text: "e\u{0301} か\u{3099}っこう \u{1100}\u{1161}").map(
        \.id.entryID)
        == ["latin-nfd"])
    #expect(LoadedPostSearch.filter(rows, text: "かっこう").isEmpty)
    // Grapheme cluster boundaries match Swift String.contains semantics.
    #expect(LoadedPostSearch.filter(rows, text: "👨").map(\.id.entryID) == ["emoji-separate"])
    #expect(
      LoadedPostSearch.filter(rows, text: "👨‍👩‍👧").map(\.id.entryID)
        == ["emoji-zwj", "emoji-separate"])
    #expect(LoadedPostSearch.filter(rows, text: "🇸🇯").isEmpty)
    #expect(LoadedPostSearch.filter(rows, text: "🇯🇵").map(\.id.entryID) == ["emoji-zwj"])
    #expect(LoadedPostSearch.filter(rows, text: "line break").map(\.id.entryID) == ["emoji-zwj"])
    // Whitespace-only query returns all rows untouched.
    #expect(LoadedPostSearch.filter(rows, text: " \t\n\u{3000} ").map(\.id) == rows.map(\.id))
    // Unavailable post is never indexed or matched.
    #expect(post(in: rows[5])?.hasLoadedSearchDocument == false)
    #expect(LoadedPostSearch.count(rows) == 5)
  }

  @Test func chinesePhrasesWidthFoldingLinksMentionsQuotesAndCardsMatchReliably() {
    let query = QueryIdentity(account: owner.id, timeline: .bookmarks)
    let raw = "今天看了一篇ＳｗｉｆｔＵＩ（２０２６）架构总结，非常实用\n详见 https://t.co/doc @roost_dev #中文话题"
    let linkStart = raw.unicodeScalars.distance(
      from: raw.unicodeScalars.startIndex,
      to: raw.range(of: "https://t.co/doc")!.lowerBound.samePosition(in: raw.unicodeScalars)!)
    let linkEnd = linkStart + "https://t.co/doc".unicodeScalars.count
    let rendered = TextRenderer.render(
      TextDocument(
        rawText: raw,
        textRevision: "r1",
        indexUnit: .unicodeScalar,
        entities: [
          TextEntity(
            range: TextOffsets(linkStart, linkEnd), kind: .url, textRevision: "r1",
            rawURL: "https://t.co/doc", expandedURL: "https://example.com/swiftui-2026",
            display: "example.com/swiftui-2026")
        ])
    ).attributedString()

    let bodyPost = PostRowModel(
      id: PostIdentity(postID: "zh-body"), owner: owner, revision: 1,
      author: UserRowModel(
        id: UserIdentity(userID: "u-zh"), name: "林深", username: "linshen_dev",
        avatar: nil, bio: nil, followers: nil, following: nil, available: true),
      text: rendered, createdAt: nil, counts: [:], media: [], quote: nil, repostedBy: nil,
      article: nil, available: true)

    let availableQuote = QuoteRowModel(
      id: PostIdentity(postID: "q-1"), author: "引用作者",
      text: AttributedString("被引用帖子的中文关键短语：并发安全"),
      available: true, username: "quoted_handle")
    let quotedPost = PostRowModel(
      id: PostIdentity(postID: "zh-quote"), owner: owner, revision: 1, author: nil,
      text: AttributedString("转发一条精选"), createdAt: nil, counts: [:], media: [],
      quote: availableQuote, repostedBy: nil, article: nil, available: true)

    let unavailableQuote = QuoteRowModel(
      id: PostIdentity(postID: "q-hidden"), author: "不可见作者",
      text: AttributedString("隐藏的引用正文"), available: false, username: "hidden_quote")
    let unavailableQuotePost = PostRowModel(
      id: PostIdentity(postID: "zh-quote-unavailable"), owner: owner, revision: 1, author: nil,
      text: AttributedString("普通外壳"), createdAt: nil, counts: [:], media: [],
      quote: unavailableQuote, repostedBy: nil, article: nil, available: true)

    let articlePreviewPost = PostRowModel(
      id: PostIdentity(postID: "zh-article"), owner: owner, revision: 1, author: nil,
      text: AttributedString("长文标题"), createdAt: nil, counts: [:], media: [], quote: nil,
      repostedBy: nil,
      article: ArticlePreview(
        id: "art-zh", title: "长文标题", preview: "这里有文章导语里的中文摘要"),
      available: true)

    var cardPost = PostRowModel(
      id: PostIdentity(postID: "zh-card"), owner: owner, revision: 1, author: nil,
      text: AttributedString("分享链接"), createdAt: nil, counts: [:], media: [], quote: nil,
      repostedBy: nil, article: nil, available: true,
      card: PostCard(
        kind: .summary, url: URL(string: "https://example.com/guide")!,
        title: "卡片标题：深入理解渲染", summary: "卡片简介说明"))

    let rows = [
      makeRow(entry: "zh-body", query: query, post: bodyPost),
      makeRow(entry: "zh-quote", query: query, post: quotedPost),
      makeRow(entry: "zh-quote-unavailable", query: query, post: unavailableQuotePost),
      makeRow(entry: "zh-article", query: query, post: articlePreviewPost),
      makeRow(entry: "zh-card", query: query, post: cardPost),
    ]

    // Copied Chinese phrase with full-width/half-width ASCII & punctuation, newline, link, mention.
    #expect(
      LoadedPostSearch.filter(rows, text: "swiftui(2026)架构总结,非常实用").map(\.id.entryID)
        == ["zh-body"])
    #expect(
      LoadedPostSearch.filter(rows, text: "非常实用\n详见 example.com/swiftui-2026 @ROOST_DEV #中文话题")
        .map(\.id.entryID) == ["zh-body"])
    #expect(LoadedPostSearch.filter(rows, text: "林深 linshen_dev").map(\.id.entryID) == ["zh-body"])

    // Available quote body/author/username match; unavailable quote never matches.
    #expect(
      LoadedPostSearch.filter(rows, text: "并发安全 引用作者 quoted_handle").map(\.id.entryID)
        == ["zh-quote"])
    #expect(LoadedPostSearch.filter(rows, text: "隐藏的引用正文").isEmpty)
    #expect(LoadedPostSearch.filter(rows, text: "hidden_quote").isEmpty)

    // Article preview snippet and link card title/summary match.
    #expect(
      LoadedPostSearch.filter(rows, text: "中文摘要").map(\.id.entryID) == ["zh-article"])
    #expect(
      LoadedPostSearch.filter(rows, text: "深入理解渲染 卡片简介说明").map(\.id.entryID)
        == ["zh-card"])

    // Mutating card invalidates cached search document.
    cardPost.card = PostCard(
      kind: .summary, url: URL(string: "https://example.com/guide")!,
      title: "更新后的卡片标题", summary: "新的简介")
    let updatedCardRow = makeRow(entry: "zh-card", query: query, post: cardPost)
    #expect(LoadedPostSearch.filter([updatedCardRow], text: "深入理解渲染").isEmpty)
    #expect(
      LoadedPostSearch.filter([updatedCardRow], text: "更新后的卡片标题").map(\.id.entryID)
        == ["zh-card"])

    // `hasMatch` short-circuit helper agrees with `filter`.
    #expect(LoadedPostSearch.hasMatch(in: rows, text: "swiftui(2026)架构总结"))
    #expect(!LoadedPostSearch.hasMatch(in: rows, text: "完全不存在的中文短语"))
    #expect(!LoadedPostSearch.hasMatch(in: rows, text: "   \n\t "))
  }

  @Test func longPostsRemainSearchableWithoutRetainingAnotherLargeDocument() {
    let query = QueryIdentity(account: owner.id, timeline: .bookmarks)
    for part in ["a", "字"] {
      let long = makePost(id: "large", text: String(repeating: part, count: 20_000) + " café")
      let row = makeRow(entry: "large", query: query, post: long)
      #expect(LoadedPostSearch.filter([row], text: "CAFE") == [row])
      #expect(LoadedPostSearch.filter([row], text: "unknown").isEmpty)
      #expect(!long.hasLoadedSearchDocument)
    }
  }

  @Test(arguments: [TimelineKind.bookmarks, .community])
  func indexingIsLazyBoundedAndExcludesColdStartEmptyQueriesHiddenAndOtherTimelines(
    _ timeline: TimelineKind
  ) async throws {
    let localSnapshot = try await snapshot(timeline, owner: timeline == .community ? "c" : nil)
    let query = localSnapshot.binding.query
    let visible = makeRow(
      entry: "visible", query: query, post: makePost(id: "p1", text: "Visible café post"))
    let recommended = makeRow(
      entry: "recommended", query: query,
      post: makePost(id: "p2", text: "Hidden café recommendation"),
      purpose: .followRecommendation)
    let keywordHidden = makeRow(
      entry: "keyword-hidden", query: query,
      post: makePost(id: "p3", text: "Muted café post"))
    let repostHidden = makeRow(
      entry: "repost-hidden", query: query,
      post: makePost(id: "p4", text: "Repost café post", isRepost: true))
    let unavailable = makeRow(
      entry: "unavailable", query: query,
      post: makePost(id: "p5", text: "Unavailable café post", available: false))
    let rawRows = [visible, recommended, keywordHidden, repostHidden, unavailable]
    let options = ReadingProjectionOptions(
      hideRecommendedFollows: true, deduplicate: false, hiddenPostTypes: [.reposts])
    let feedKeywords = try KeywordFilterList(text: "muted").makeMatcher()

    // Cold start and whitespace-only search build zero search documents.
    for emptyQuery in ["", "  \t\n\u{3000} "] {
      let prepared = try await TimelinePresentation.prepare(
        TimelinePresentationInput(
          snapshot: localSnapshot, rawRows: rawRows, previousRows: [], previousLocalRows: [],
          previousState: nil, newPostEntries: [], noticeDismissed: false, options: options,
          searchText: emptyQuery, feedKeywords: feedKeywords))
      #expect(prepared.loadedPostCount == 1)
      #expect(prepared.matchingPostCount == 1)
      for row in rawRows {
        #expect(post(in: row)?.hasLoadedSearchDocument == false)
      }
    }

    // Active search indexes only the projected visible, available post.
    let searched = try await TimelinePresentation.prepare(
      presentationInput(
        localSnapshot, rows: rawRows, options: options, text: "cafe", feedKeywords: feedKeywords))
    #expect(searched.rows.map(\.id.entryID) == ["visible"])
    #expect(searched.loadedPostCount == 1 && searched.matchingPostCount == 1)
    #expect(post(in: visible)?.hasLoadedSearchDocument == true)
    #expect(post(in: recommended)?.hasLoadedSearchDocument == false)
    #expect(post(in: keywordHidden)?.hasLoadedSearchDocument == false)
    #expect(post(in: repostHidden)?.hasLoadedSearchDocument == false)
    #expect(post(in: unavailable)?.hasLoadedSearchDocument == false)

    // Non-local-search timelines never index even when searchText is populated.
    let homeSnapshot = try await snapshot(.home)
    let homeRow = makeRow(
      entry: "home-row", query: homeSnapshot.binding.query,
      post: makePost(id: "hp1", text: "Home café post"))
    let homePrepared = try await TimelinePresentation.prepare(
      presentationInput(homeSnapshot, rows: [homeRow], text: "cafe"))
    #expect(homePrepared.rows.count == 1 && homePrepared.loadedPostCount == 0)
    #expect(post(in: homeRow)?.hasLoadedSearchDocument == false)
  }

  @Test func editRevisionAccountAndAvailabilityChangesNeverReuseStaleSearchText() async throws {
    let firstSnapshot = try await snapshot(.bookmarks)
    let firstQuery = firstSnapshot.binding.query
    let original = makeRow(
      entry: "e1", query: firstQuery, post: makePost(id: "p1", text: "Original alpha", revision: 1))
    let firstSearch = try await TimelinePresentation.prepare(
      presentationInput(firstSnapshot, rows: [original], text: "alpha"))
    #expect(firstSearch.rows.count == 1)

    // New edit revision replaces text; old term must not match, new term must match.
    let edited = makeRow(
      entry: "e1", query: firstQuery, post: makePost(id: "p1", text: "Edited beta", revision: 2))
    let staleCheck = try await TimelinePresentation.prepare(
      presentationInput(firstSnapshot, rows: [edited], text: "alpha", after: firstSearch))
    #expect(staleCheck.rows.isEmpty && staleCheck.matchingPostCount == 0)
    #expect(staleCheck.loadedPostCount == 1)
    #expect(staleCheck.localRowVersions[edited.id] != firstSearch.localRowVersions[original.id])

    let updatedMatch = try await TimelinePresentation.prepare(
      presentationInput(firstSnapshot, rows: [edited], text: "beta", after: staleCheck))
    #expect(updatedMatch.rows.map(\.id.entryID) == ["e1"])

    // Availability flip to unavailable removes post from matches and counts.
    let unavailable = makeRow(
      entry: "e1", query: firstQuery,
      post: makePost(id: "p1", text: "Edited beta", available: false, revision: 3))
    let unavailableResult = try await TimelinePresentation.prepare(
      presentationInput(firstSnapshot, rows: [unavailable], text: "beta", after: updatedMatch))
    #expect(unavailableResult.rows.isEmpty && unavailableResult.loadedPostCount == 0)
    #expect(post(in: unavailable)?.hasLoadedSearchDocument == false)

    // Different account/session starts clean without cross-account leakage.
    let otherOwner = AccountRef(id: AccountID(userID: "other-owner"), sessionGeneration: 2)
    let otherSnapshot = try await snapshot(.bookmarks, account: otherOwner)
    let otherRow = makeRow(
      entry: "e1", query: otherSnapshot.binding.query,
      post: makePost(id: "p1", text: "Gamma", account: otherOwner))
    let otherResult = try await TimelinePresentation.prepare(
      presentationInput(otherSnapshot, rows: [otherRow], text: "beta"))
    #expect(otherResult.rows.isEmpty && otherResult.loadedPostCount == 1)
  }

  @Test func modulesPreserveOccurrencesRowVersionsAndDedupCountsAcrossSequentialQueries()
    async throws
  {
    let community = try await snapshot(.community, owner: "comm-1")
    let query = community.binding.query
    let moduleID = EntryIdentity(query: query, entryID: "module-1")
    let occA = OccurrenceIdentity(
      entry: moduleID, post: PostIdentity(postID: "p-shared"), sortIndex: "100", childID: "child-a")
    let occB = OccurrenceIdentity(
      entry: moduleID, post: PostIdentity(postID: "p-b"), sortIndex: "99", childID: "child-b")
    let module = TimelineEntryRow(
      id: moduleID, pinned: false,
      children: [
        TimelineChildRow(
          id: "child-a", content: .post(makePost(id: "p-shared", text: "Café alpha 250"))),
        TimelineChildRow(
          id: "child-b", content: .post(makePost(id: "p-b", text: "Café beta 100"))),
      ],
      occurrences: [occA, occB], preservesContext: true)
    let duplicate = makeRow(
      entry: "dup-row", query: query, post: makePost(id: "p-shared", text: "Café alpha 250"),
      preservesContext: true)
    let rows = [module, duplicate]

    let initial = try await TimelinePresentation.prepare(
      presentationInput(community, rows: rows))
    #expect(initial.loadedPostCount == 2 && initial.matchingPostCount == 2)
    #expect(initial.keyboardTargets.modules == [0: .init(postIndex: 0, routeIndex: 0)])

    // Matching all children keeps exact rows, occurrences, and row versions.
    let allMatched = try await TimelinePresentation.prepare(
      presentationInput(community, rows: rows, text: "cafe", after: initial, loadedCount: true))
    #expect(!allMatched.rowsChanged && !allMatched.localRowsChanged)
    #expect(allMatched.rowVersions == initial.rowVersions)
    #expect(allMatched.localRowVersions == initial.localRowVersions)
    #expect(allMatched.rows[0].occurrences == [occA, occB])
    #expect(allMatched.loadedPostCount == 2 && allMatched.matchingPostCount == 2)

    // Partial module match filters children and occurrences, rotates module rowVersion,
    // deduplicates repeated matching post ID, and leaves mounted original untouched.
    let partial = try await TimelinePresentation.prepare(
      presentationInput(
        community, rows: rows, text: "cafe 250", after: allMatched, loadedCount: true))
    #expect(partial.rowsChanged && !partial.localRowsChanged)
    #expect(partial.rows.count == 2)
    #expect(partial.rows[0].children.map(\.id) == ["child-a"])
    #expect(partial.rows[0].occurrences == [occA])
    #expect(partial.rowVersions[moduleID] != initial.rowVersions[moduleID])
    #expect(partial.rowVersions[duplicate.id] == initial.rowVersions[duplicate.id])
    #expect(partial.localRowVersions == initial.localRowVersions)
    #expect(partial.localSearchRows[0].children.count == 2)
    #expect(partial.loadedPostCount == 2 && partial.matchingPostCount == 1)
    // The filtered module now shows one post, so it needs no keyboard target of its own.
    #expect(partial.keyboardTargets.isEmpty)
    #expect(partial.keyboardPost(for: moduleID)?.id == PostIdentity(postID: "p-shared"))
    #expect(partial.keyboardRoute(for: moduleID) == .post(PostIdentity(postID: "p-shared")))

    // Clearing restores both children and occurrences.
    let cleared = try await TimelinePresentation.prepare(
      presentationInput(community, rows: rows, after: partial, loadedCount: true))
    #expect(cleared.rows == initial.rows)
    #expect(cleared.localRowVersions == initial.localRowVersions)
    #expect(cleared.loadedPostCount == 2 && cleared.matchingPostCount == 2)
  }

  @Test @MainActor func cancelledSearchStopsBeforeIndexingRows() async throws {
    let community = try await snapshot(.community, owner: "c")
    let query = community.binding.query
    let rows = (0..<20).map { index in
      makeRow(
        entry: "entry-\(index)", query: query,
        post: makePost(id: "post-\(index)", text: "Café 日誌 \(index)"))
    }
    let terms = LoadedPostSearch.parseTerms("cafe 19")
    let task = Task { @MainActor in
      try LoadedPostSearch.filter(rows, terms: terms)
    }
    task.cancel()
    do {
      _ = try await task.value
      Issue.record("Cancelled search filter unexpectedly returned rows")
    } catch is CancellationError {
    }
    for row in rows {
      #expect(post(in: row)?.hasLoadedSearchDocument == false)
    }
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func sequentialSearchClearAndCloseKeepExactModelSemantics() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let query = QueryIdentity(account: owner.id, timeline: .community, owner: "comm")
    let cache = try TimelineFileCache(root: root)
    do {
      let seeding = TimelineStore()
      let binding = try await seeding.bind(slotID: UUID(), query: query, account: owner)
      let ticket = try await seeding.begin(.refresh, binding: binding)
      var posts: [PostPatch] = []
      var entries: [TimelineEntry] = []
      for index in 0..<30 {
        let id = PostIdentity(postID: "post-\(index)")
        var patch = PostPatch(id: id)
        patch.content = .value(
          .plain(
            TextDocument(
              rawText: "The quick brown fox café 日誌 详细阅读。 \(index)",
              textRevision: "rev-\(index)", indexUnit: .unicodeScalar)))
        posts.append(patch)
        entries.append(
          TimelineEntry(
            id: EntryIdentity(query: query, entryID: "entry-\(index)"),
            sortIndex: String(999 - index),
            content: .item(.post(.present(id), repost: nil))))
      }
      var delta = EntityDelta()
      delta.posts = posts
      try await seeding.commit(
        NormalizedBatch(
          entities: delta,
          patch: TimelinePatch(
            query: query, direction: .refresh, instructions: [.clear, .add(entries)]),
          issues: []),
        ticket: ticket,
        lease: RequestLease(
          credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
          queryGeneration: ticket.generation))
      let write = try await cache.prepareWrite(query: query, owner: owner)
      try await cache.write(seeding.archive(binding), ticket: write)
      await seeding.unbind(binding)
    }
    let reader = TimelineReader(
      store: TimelineStore(), cache: cache, source: UnconfiguredTimelineDataSource())
    let model = TimelinePageModel()
    model.start(query: query, account: owner, reader: reader, refresh: false)
    try await waitForObservation { model.phase == .ready && model.rows.count == 30 }
    let originalRows = model.rows
    #expect(originalRows.count == 30)
    #expect(model.localSearchRows == originalRows)
    #expect(model.loadedLocalPostCount == 30 && model.matchingLocalPostCount == 30)

    await model.searchLoadedPosts("c")?.value
    #expect(model.rows.count == 30 && model.matchingLocalPostCount == 30)
    #expect(model.localSearchRows == originalRows)

    await model.searchLoadedPosts("cafe 2")?.value
    #expect(model.rows.count == 12 && model.matchingLocalPostCount == 12)
    #expect(model.loadedLocalPostCount == 30 && model.localSearchRows == originalRows)

    await model.searchLoadedPosts("cafe 25")?.value
    #expect(model.rows.map(\.id.entryID) == ["entry-25"])
    #expect(model.matchingLocalPostCount == 1 && model.loadedLocalPostCount == 30)

    await model.searchLoadedPosts("")?.value
    #expect(model.rows == originalRows && !model.isSearchingLoadedPosts)
    #expect(model.matchingLocalPostCount == 30 && model.loadedLocalPostCount == 30)

    // Rapid unawaited sequence cancels superseded work and settles on the final term.
    let first = model.searchLoadedPosts("cafe 2")
    let second = model.searchLoadedPosts("cafe 25")
    let final = model.searchLoadedPosts("详细 19")
    await first?.value
    await second?.value
    await final?.value
    #expect(model.localSearchText == "详细 19")
    #expect(model.rows.map(\.id.entryID) == ["entry-19"])
    #expect(model.matchingLocalPostCount == 1 && model.loadedLocalPostCount == 30)

    await model.stop()?.value
    #expect(model.localSearchText.isEmpty)
    #expect(model.rows.isEmpty && model.localSearchRows.isEmpty)
    #expect(model.loadedLocalPostCount == 0 && model.matchingLocalPostCount == 0)
  }
}
