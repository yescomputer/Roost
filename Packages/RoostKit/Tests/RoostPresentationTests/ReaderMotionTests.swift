import CoreGraphics
import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

/// What the reader's own changes need before they can move on screen: the change is there at
/// once, in the same transaction as the animation that shows it.
@MainActor
struct ReaderMotionTests {
  private let owner = AccountRef(id: AccountID(userID: "motion-history"), sessionGeneration: 1)

  private actor HistoryStore: SearchHistoryStoring {
    var stored: [RecentSearch]
    init(_ stored: [RecentSearch]) { self.stored = stored }
    func synchronize(_ owner: AccountRef) async {}
    func read(owner: AccountRef) async throws -> [RecentSearch] { stored }
    func record(_ term: String, filter: SearchResultFilter, owner: AccountRef) async throws
      -> [RecentSearch]
    { stored }
    func clear(owner: AccountRef) async throws { stored = [] }
    func remove(_ id: UUID, owner: AccountRef) async throws -> [RecentSearch] {
      stored.removeAll { $0.id == id }
      return stored
    }
  }

  private func entry(_ term: String) -> RecentSearch {
    RecentSearch(id: UUID(), term: term, filter: .top, lastUsedAt: Date())
  }

  @Test func recentSearchesLeaveAtOnceAndTheStoreConfirms() async throws {
    let first = entry("swift")
    let second = entry("roost")
    let store = HistoryStore([first, second])
    let history = SearchHistoryModel(store: store, owner: owner)
    history.reload()
    try await waitUntil { history.entries.count == 2 }

    // Removing one leaves the list in the same turn, so `withAnimation` can carry it.
    history.remove(first)
    #expect(history.entries.map(\.id) == [second.id])
    try await waitUntil { await store.stored.map(\.id) == [second.id] }
    #expect(history.entries.map(\.id) == [second.id])

    history.clear()
    #expect(history.entries.isEmpty)
    try await waitUntil { await store.stored.isEmpty }
    #expect(history.entries.isEmpty)
  }

  @Test func dragToDismissProgressReachesFullAtHalfTheHeight() {
    #expect(GalleryPhotoZoomPolicy.dragDismissProgress(translation: 0, height: 800) == 0)
    #expect(GalleryPhotoZoomPolicy.dragDismissProgress(translation: 200, height: 800) == 0.5)
    #expect(GalleryPhotoZoomPolicy.dragDismissProgress(translation: 600, height: 800) == 1)
    #expect(GalleryPhotoZoomPolicy.dragDismissProgress(translation: -40, height: 800) == 0)
    #expect(GalleryPhotoZoomPolicy.dragDismissProgress(translation: 100, height: 0) == 0)
  }

  private func waitUntil(_ condition: @MainActor () async -> Bool) async throws {
    for _ in 0..<200 {
      if await condition() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("condition not met")
  }
}
