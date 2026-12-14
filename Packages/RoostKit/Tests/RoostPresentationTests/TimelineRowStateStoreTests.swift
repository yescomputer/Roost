import Foundation
import Observation
import RoostApplication
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostTestSupport
import RoostText
import Testing

@testable import RoostDomain
@testable import RoostUI

@MainActor struct TimelineRowStateStoreTests {
  private let owner = AccountRef(id: AccountID(userID: "row-state-reader"), sessionGeneration: 1)
  private let otherAccount = AccountRef(
    id: AccountID(userID: "row-state-other"), sessionGeneration: 1)

  private func homeQuery(account: AccountID? = nil) -> QueryIdentity {
    QueryIdentity(account: account ?? owner.id, timeline: .home, sort: "ranked")
  }

  private func detailQuery(postID: String) -> QueryIdentity {
    QueryIdentity(account: owner.id, timeline: .post, owner: postID)
  }

  private actor CountingTranslator: PostTranslating {
    private(set) var requests: [PostTranslationRequest] = []
    private var continuations:
      [CheckedContinuation<RoostDomain.Translation, PostTranslationError>] = []
    var suspendRequests = false
    var nextError: PostTranslationError?

    func setSuspend(_ suspend: Bool) { suspendRequests = suspend }
    func setError(_ error: PostTranslationError?) { nextError = error }

    func translate(_ request: PostTranslationRequest) async throws(PostTranslationError)
      -> RoostDomain.Translation
    {
      requests.append(request)
      if suspendRequests {
        return try await withCheckedThrowingContinuation { continuation in
          continuations.append(continuation)
        }
      }
      if let nextError { throw nextError }
      return RoostDomain.Translation(
        sourceRevision: request.textRevision, text: "Translated \(request.post.postID)",
        detectedSource: "ja", provider: RoostDomain.Translation.xProvider)
    }

    func resumeFirst(with result: Result<RoostDomain.Translation, PostTranslationError>) {
      guard !continuations.isEmpty else { return }
      let continuation = continuations.removeFirst()
      switch result {
      case .success(let value): continuation.resume(returning: value)
      case .failure(let error): continuation.resume(throwing: error)
      }
    }
  }

  private func translationInput(
    postID: String, revision: String = "rev-1", automatic: Bool = true, active: Bool = true
  ) -> PostTranslationInput {
    PostTranslationInput(
      request: PostTranslationRequest(
        owner: owner, post: PostIdentity(postID: postID), textRevision: revision, target: "en",
        providerKey: RoostDomain.Translation.xProvider, configurationFingerprint: "x-v1"),
      embedded: nil, automatic: automatic, eligible: true, active: active)
  }

  @Test func isolatesOccurrencesChildrenPlacementsAndPages() {
    let query = homeQuery()
    let postID = PostIdentity(postID: "shared-post")
    let quoteID = PostIdentity(postID: "shared-quote")
    let otherQuoteID = PostIdentity(postID: "other-quote")

    let entry1 = EntryIdentity(query: query, entryID: "entry-1")
    let entry2 = EntryIdentity(query: query, entryID: "entry-2")
    let moduleEntry = EntryIdentity(query: query, entryID: "module-1")

    let occ1Post = TimelineRowStateKey.entry(entry1, child: "c1", placement: .post(postID))
    let occ1Quote = TimelineRowStateKey.entry(entry1, child: "c1", placement: .quote(quoteID))
    let occ1OtherQuote = TimelineRowStateKey.entry(
      entry1, child: "c1", placement: .quote(otherQuoteID))
    let occ2Post = TimelineRowStateKey.entry(entry2, child: "c1", placement: .post(postID))
    let occ2Quote = TimelineRowStateKey.entry(entry2, child: "c1", placement: .quote(quoteID))
    let modChildA = TimelineRowStateKey.entry(
      moduleEntry, child: "child-a", placement: .post(postID))
    let modChildB = TimelineRowStateKey.entry(
      moduleEntry, child: "child-b", placement: .post(postID))
    let focalPost = TimelineRowStateKey.focal(
      query: detailQuery(postID: postID.postID), account: owner, placement: .post(postID))
    let focalQuote = TimelineRowStateKey.focal(
      query: detailQuery(postID: postID.postID), account: owner, placement: .quote(quoteID))

    let homeStore = TimelineRowStateStore()
    let detailStore = TimelineRowStateStore()

    let mediaA = MediaIdentity.remote("media-a")
    let mediaB = MediaIdentity.remote("media-b")

    homeStore.setTextExpanded(true, for: occ1Post)
    homeStore.setMediaWarningRevealed(true, for: occ1Post)
    homeStore.setSelectedMedia(mediaA, for: occ1Post)
    homeStore.setBookmarkRemoved(true, for: occ1Post)
    homeStore.setTextExpanded(true, for: occ1Quote)
    homeStore.setTextExpanded(true, for: modChildA)
    let occ1PostTranslation = homeStore.translation(for: occ1Post)
    let occ1QuoteTranslation = homeStore.translation(for: occ1Quote)

    // Same post in a second entry on the same page remains independent.
    #expect(homeStore.isTextExpanded(for: occ1Post))
    #expect(!homeStore.isTextExpanded(for: occ2Post))
    #expect(!homeStore.isMediaWarningRevealed(for: occ2Post))
    #expect(homeStore.selectedMedia(for: occ2Post) == nil)
    #expect(!homeStore.isBookmarkRemoved(for: occ2Post))
    #expect(homeStore.translation(for: occ2Post) !== occ1PostTranslation)

    // Quote placement is isolated from post body and from other quote IDs / occurrences.
    #expect(homeStore.isTextExpanded(for: occ1Quote))
    #expect(!homeStore.isTextExpanded(for: occ1OtherQuote))
    #expect(!homeStore.isTextExpanded(for: occ2Quote))
    #expect(occ1QuoteTranslation !== occ1PostTranslation)
    #expect(homeStore.translation(for: occ2Quote) !== occ1QuoteTranslation)

    // Two children in the same module entry remain independent.
    #expect(homeStore.isTextExpanded(for: modChildA))
    #expect(!homeStore.isTextExpanded(for: modChildB))

    // Another page (detail store) is completely isolated even for the same post/quote.
    #expect(!detailStore.isTextExpanded(for: occ1Post))
    #expect(!detailStore.isTextExpanded(for: focalPost))
    #expect(!detailStore.isMediaWarningRevealed(for: focalPost))
    detailStore.setSelectedMedia(mediaB, for: focalPost)
    detailStore.setTextExpanded(true, for: focalQuote)
    #expect(detailStore.selectedMedia(for: focalPost) == mediaB)
    #expect(detailStore.isTextExpanded(for: focalQuote))
    #expect(homeStore.selectedMedia(for: occ1Post) == mediaA)
    #expect(!homeStore.isTextExpanded(for: focalQuote))
  }

  @Test func singleSlotMutationDoesNotNotifyOtherSlotsOrUnrelatedFields() async {
    let query = homeQuery()
    let postA = PostIdentity(postID: "p-a")
    let postB = PostIdentity(postID: "p-b")
    let keyA = TimelineRowStateKey.entry(
      EntryIdentity(query: query, entryID: "e-a"), child: "e-a", placement: .post(postA))
    let keyB = TimelineRowStateKey.entry(
      EntryIdentity(query: query, entryID: "e-b"), child: "e-b", placement: .post(postB))
    let quoteKeyA = TimelineRowStateKey.entry(
      EntryIdentity(query: query, entryID: "e-a"), child: "e-a", placement: .quote(postB))

    let store = TimelineRowStateStore()
    #expect(!store.isTextExpanded(for: keyA))
    #expect(!store.isTextExpanded(for: keyB))
    #expect(!store.isTextExpanded(for: quoteKeyA))

    // Mutating keyB or quoteKeyA must not notify observers of keyA.isTextExpanded.
    let unrelatedSlotCount = await countNotifications(
      observing: { _ = store.isTextExpanded(for: keyA) },
      during: {
        store.setTextExpanded(true, for: keyB)
        store.setMediaWarningRevealed(true, for: keyB)
        store.setSelectedMedia(.remote("m-2"), for: keyB)
        store.setBookmarkRemoved(true, for: keyB)
        store.setTextExpanded(true, for: quoteKeyA)
      })
    #expect(unrelatedSlotCount == 0)

    // Mutating OTHER properties on the SAME slot keyA must not notify keyA.isTextExpanded.
    let siblingFieldCount = await countNotifications(
      observing: { _ = store.isTextExpanded(for: keyA) },
      during: {
        store.setMediaWarningRevealed(true, for: keyA)
        store.setSelectedMedia(.remote("m-1"), for: keyA)
        store.setBookmarkRemoved(true, for: keyA)
      })
    #expect(siblingFieldCount == 0)

    // Mutating keyA.isTextExpanded notifies exactly once; writing the same value notifies zero times.
    let targetFlipCount = await countNotifications(
      observing: { _ = store.isTextExpanded(for: keyA) },
      during: { store.setTextExpanded(true, for: keyA) })
    #expect(targetFlipCount == 1)

    let idempotentCount = await countNotifications(
      observing: { _ = store.isTextExpanded(for: keyA) },
      during: { store.setTextExpanded(true, for: keyA) })
    #expect(idempotentCount == 0)

    // Mutating keyA.isTextExpanded does not notify keyA.isBookmarkRemoved.
    let bookmarkCount = await countNotifications(
      observing: { _ = store.isBookmarkRemoved(for: keyA) },
      during: { store.setTextExpanded(false, for: keyA) })
    #expect(bookmarkCount == 0)

    // collapseAllBodyText notifies expanded body slots (keyB), not already-collapsed keyA or quoteKeyA.
    let collapsedANotifications = await countNotifications(
      observing: { _ = store.isTextExpanded(for: keyA) },
      during: { store.collapseAllBodyText() })
    #expect(collapsedANotifications == 0)

    store.setTextExpanded(true, for: keyA)
    let quoteNotificationsOnBodyCollapse = await countNotifications(
      observing: { _ = store.isTextExpanded(for: quoteKeyA) },
      during: { store.collapseAllBodyText() })
    #expect(quoteNotificationsOnBodyCollapse == 0)
    #expect(!store.isTextExpanded(for: keyA))
    #expect(!store.isTextExpanded(for: keyB))
    #expect(store.isTextExpanded(for: quoteKeyA))
  }

  @Test func collapseResetsOnlyTargetPlacementAndPreservesOtherReadingState() {
    let query = homeQuery()
    let postKey = TimelineRowStateKey.entry(
      EntryIdentity(query: query, entryID: "e-1"), child: "e-1",
      placement: .post(PostIdentity(postID: "p-1")))
    let quoteKey = TimelineRowStateKey.entry(
      EntryIdentity(query: query, entryID: "e-1"), child: "e-1",
      placement: .quote(PostIdentity(postID: "q-1")))

    let store = TimelineRowStateStore()
    store.setTextExpanded(true, for: postKey)
    store.setMediaWarningRevealed(true, for: postKey)
    store.setSelectedMedia(.remote("m-3"), for: postKey)
    store.setBookmarkRemoved(true, for: postKey)
    store.setTextExpanded(true, for: quoteKey)

    store.collapseAllBodyText()
    #expect(!store.isTextExpanded(for: postKey))
    #expect(store.isTextExpanded(for: quoteKey))
    #expect(store.isMediaWarningRevealed(for: postKey))
    #expect(store.selectedMedia(for: postKey) == .remote("m-3"))
    #expect(store.isBookmarkRemoved(for: postKey))

    store.setTextExpanded(true, for: postKey)
    store.collapseAllQuoteText()
    #expect(store.isTextExpanded(for: postKey))
    #expect(!store.isTextExpanded(for: quoteKey))
  }

  @Test func clearAndPageModelLifecycleResetRowStateOnStopQuerySwitchAccountSwitchAndSearchClear()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root),
      source: UnconfiguredTimelineDataSource())
    let model = TimelinePageModel()
    defer { model.stop() }

    let bookmarks = QueryIdentity(account: owner.id, timeline: .bookmarks)
    model.start(query: bookmarks, account: owner, reader: reader, refresh: false)
    try await waitForObservation {
      model.phase == .ready && model.owns(query: bookmarks, account: owner)
    }

    let key = TimelineRowStateKey.entry(
      EntryIdentity(query: bookmarks, entryID: "bm-1"), child: "bm-1",
      placement: .post(PostIdentity(postID: "p-1")))
    model.rowState.setTextExpanded(true, for: key)
    model.rowState.setBookmarkRemoved(true, for: key)
    model.localSearchRowState.setTextExpanded(true, for: key)
    #expect(model.rowState.count == 1)
    #expect(model.localSearchRowState.count == 1)

    // Clearing local search clears only localSearchRowState, keeping main rowState intact.
    model.searchLoadedPosts("swift")
    model.searchLoadedPosts("")
    #expect(model.localSearchRowState.count == 0)
    #expect(model.rowState.isTextExpanded(for: key))
    #expect(model.rowState.isBookmarkRemoved(for: key))

    // Switching query clears page rowState.
    let home = homeQuery()
    model.start(query: home, account: owner, reader: reader, refresh: false)
    try await waitForObservation {
      model.phase == .ready && model.owns(query: home, account: owner)
    }
    #expect(model.rowState.count == 0)
    #expect(!model.rowState.isTextExpanded(for: key))

    // Switching account clears page rowState.
    let homeKey = TimelineRowStateKey.entry(
      EntryIdentity(query: home, entryID: "h-1"), child: "h-1",
      placement: .post(PostIdentity(postID: "p-2")))
    model.rowState.setMediaWarningRevealed(true, for: homeKey)
    #expect(model.rowState.isMediaWarningRevealed(for: homeKey))
    let otherHome = homeQuery(account: otherAccount.id)
    model.start(query: otherHome, account: otherAccount, reader: reader, refresh: false)
    try await waitForObservation {
      model.phase == .ready && model.owns(query: otherHome, account: otherAccount)
    }
    #expect(model.rowState.count == 0)

    // Stopping the page clears rowState and notifies any active observer.
    let otherKey = TimelineRowStateKey.entry(
      EntryIdentity(query: otherHome, entryID: "o-1"), child: "o-1",
      placement: .post(PostIdentity(postID: "p-3")))
    model.rowState.setTextExpanded(true, for: otherKey)
    let clearedNotifications = await countNotifications(
      observing: { _ = model.rowState.isTextExpanded(for: otherKey) },
      during: { model.stop() })
    #expect(clearedNotifications == 1)
    #expect(model.rowState.count == 0)
  }

  @Test func inlineTranslationSurvivesScrollOutWithoutDuplicateRequestAndIsolatesCancelledAttempts()
    async throws
  {
    let query = homeQuery()
    let postID = PostIdentity(postID: "tr-post")
    let keyA = TimelineRowStateKey.entry(
      EntryIdentity(query: query, entryID: "e-a"), child: "e-a", placement: .post(postID))
    let keyB = TimelineRowStateKey.entry(
      EntryIdentity(query: query, entryID: "e-b"), child: "e-b", placement: .post(postID))

    let store = TimelineRowStateStore()
    let translator = CountingTranslator()

    // 1. Auto-translate completes on occurrence A.
    let modelA = store.translation(for: keyA)
    let activeA = translationInput(postID: postID.postID, automatic: true, active: true)
    await modelA.runAutomaticLifecycle(for: activeA, wait: {})
    await modelA.run(using: translator)
    #expect(await translator.requests.count == 1)
    guard case .translated(let resultA) = modelA.displayState(for: activeA.request) else {
      Issue.record("Expected translated state for occurrence A")
      return
    }
    #expect(resultA.text == "Translated tr-post")

    // 2. Simulate scroll-out (inactive + onDisappear suspend) then scroll-back with the same store.
    let inactiveA = translationInput(postID: postID.postID, automatic: true, active: false)
    modelA.update(inactiveA)
    modelA.suspend()
    let recreatedA = store.translation(for: keyA)
    #expect(recreatedA === modelA)
    #expect(recreatedA.displayState(for: activeA.request) == .translated(resultA))
    await recreatedA.runAutomaticLifecycle(for: activeA, wait: {})
    await recreatedA.run(using: translator)
    #expect(await translator.requests.count == 1)

    // 3. Manual "Show original" persists across scroll-out/scroll-back without re-triggering auto.
    recreatedA.toggle(activeA)
    #expect(recreatedA.displayState(for: activeA.request) == .idle)
    recreatedA.update(inactiveA)
    recreatedA.suspend()
    await recreatedA.runAutomaticLifecycle(for: activeA, wait: {})
    await recreatedA.run(using: translator)
    #expect(recreatedA.displayState(for: activeA.request) == .idle)
    #expect(await translator.requests.count == 1)

    // 4. Failed state survives scroll-out/scroll-back and supports explicit retry.
    let modelB = store.translation(for: keyB)
    let manualB = translationInput(postID: postID.postID, automatic: false, active: true)
    await translator.setError(.failed)
    modelB.toggle(manualB)
    await modelB.run(using: translator)
    #expect(modelB.displayState(for: manualB.request) == .failed)
    #expect(modelB.failureReason(for: manualB.request) == .failed)
    modelB.update(translationInput(postID: postID.postID, automatic: false, active: false))
    modelB.suspend()
    #expect(store.translation(for: keyB).displayState(for: manualB.request) == .failed)
    #expect(store.translation(for: keyB).failureReason(for: manualB.request) == .failed)

    // 5. Suspended in-flight request never lands on its slot or another occurrence.
    await translator.setError(nil)
    await translator.setSuspend(true)
    modelB.retry(manualB)
    let inFlight = Task { @MainActor in await modelB.run(using: translator) }
    while await translator.requests.count < 3 { await Task.yield() }
    store.clear()
    await translator.resumeFirst(
      with: .success(
        RoostDomain.Translation(
          sourceRevision: "rev-1", text: "Late cancelled result", detectedSource: "ja",
          provider: RoostDomain.Translation.xProvider)))
    await inFlight.value
    #expect(modelB.displayState(for: manualB.request) == .idle)
    #expect(store.existingTranslation(for: keyB) == nil)
    #expect(store.translation(for: keyA).displayState(for: activeA.request) == .idle)
  }

  @Test func boundedCapacityEvictsLeastRecentlyUsedSlotsAndSuspendsEvictedTranslations() async {
    let query = homeQuery()
    func key(_ id: String) -> TimelineRowStateKey {
      .entry(
        EntryIdentity(query: query, entryID: id), child: id,
        placement: .post(PostIdentity(postID: id)))
    }

    let store = TimelineRowStateStore(maximumSlots: 3)
    store.setTextExpanded(true, for: key("1"))
    store.setTextExpanded(true, for: key("2"))
    let translator = CountingTranslator()
    await translator.setSuspend(true)
    let evictedCandidate = store.translation(for: key("2"))
    let input2 = translationInput(postID: "2", automatic: false, active: true)
    evictedCandidate.toggle(input2)
    let task2 = Task { @MainActor in await evictedCandidate.run(using: translator) }
    while await translator.requests.isEmpty { await Task.yield() }

    store.setTextExpanded(true, for: key("3"))
    // Refresh key "1" so key "2" becomes the least recently used slot.
    #expect(store.isTextExpanded(for: key("1")))

    // Inserting key "4" evicts key "2" and suspends its in-flight translation.
    store.setTextExpanded(true, for: key("4"))
    #expect(store.count == 3)
    #expect(store.isTextExpanded(for: key("1")))
    #expect(store.isTextExpanded(for: key("3")))
    #expect(store.isTextExpanded(for: key("4")))
    #expect(store.existingTranslation(for: key("2")) == nil)

    await translator.resumeFirst(
      with: .success(
        RoostDomain.Translation(
          sourceRevision: "rev-1", text: "Late evicted", detectedSource: "ja",
          provider: RoostDomain.Translation.xProvider)))
    await task2.value
    #expect(evictedCandidate.displayState(for: input2.request) == .idle)
    // Reading key "2" again creates a fresh default slot (and evicts the next LRU).
    #expect(!store.isTextExpanded(for: key("2")))
    #expect(store.count == 3)
  }
}
