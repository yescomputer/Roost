import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostPersistence

struct ArchiveOverlayStorageTests {
  private func fixture(_ ext: String) throws -> Data {
    let path = try #require(
      Bundle.module.url(
        forResource: "timeline-overlay", withExtension: ext, subdirectory: "Fixtures"))
    return try Data(contentsOf: path)
  }
  @Test func storedOverlayRestoresAndReencodesInTheCurrentFormat() throws {
    let old = try JSONDecoder().decode(TimelineCacheOverlay.self, from: fixture("json"))
    try old.validate()
    let data = try JSONEncoder().encode(old)
    let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(root["formatVersion"] as? Int == TimelineCacheOverlay.currentFormat)
    let restored = try JSONDecoder().decode(TimelineCacheOverlay.self, from: data)
    #expect(restored.account == old.account && restored.revision == old.revision)
    #expect(
      restored.observedPosts == old.observedPosts && restored.relationships == old.relationships)
    #expect(restored.ownProfile == old.ownProfile)
    #expect(
      restored.interactions.first?.value.projection == old.interactions.first?.value.projection)
    #expect(
      restored.removals.first?.value.original == old.removals.first?.value.original
        && restored.removals.first?.value.outerPosts == old.removals.first?.value.outerPosts
        && restored.removals.first?.value.version == old.removals.first?.value.version
        && restored.removals.first?.value.repostCount == old.removals.first?.value.repostCount)
    #expect(restored.listUpdates.first?.value.summary == old.listUpdates.first?.value.summary)
    #expect(restored.management.first?.value.revision == old.management.first?.value.revision)
  }
  @Test func storedJournalRestoresAllEightChangeKindsWithoutInventingBodies() throws {
    let old = try JSONDecoder().decode(TimelineCacheOverlay.self, from: fixture("json"))
    var overlay = TimelineCacheOverlay(account: old.account)
    try TimelineCacheOverlayJournalRecord.replay(fixture("journal"), into: &overlay)
    #expect(overlay.revision == 8)
    #expect(overlay.ownProfile == old.ownProfile && overlay.relationships == old.relationships)
    #expect(
      overlay.interactions.first?.value.projection == old.interactions.first?.value.projection)
    #expect(overlay.removedReposts == old.removedReposts)
    #expect(overlay.deletedPosts == [.init(postID: "synthetic-deleted")])
    #expect(overlay.deletedLists == ["synthetic-deleted-list"])
    #expect(overlay.listUpdates.first?.value.summary == old.listUpdates.first?.value.summary)
    #expect(overlay.management.first?.value.revision == old.management.first?.value.revision)
    #expect(overlay.interactions.values.allSatisfy { $0.projection.post.content == nil })
  }
  @Test func otherOrMalformedOverlayAndJournalVersionsAreRejected() throws {
    let overlay = try #require(
      JSONSerialization.jsonObject(with: fixture("json")) as? [String: Any])
    let account = try JSONDecoder().decode(TimelineCacheOverlay.self, from: fixture("json")).account
    let record = TimelineCacheOverlayJournalRecord(
      account: account, revision: 1, change: .listDeletion("synthetic-list"))
    let encoded = try JSONEncoder().encode(record)
    let journal = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    #expect(journal["formatVersion"] as? Int == TimelineCacheOverlay.currentFormat)
    for version: Any in [2, 4, 0, "3", true, NSNull()] {
      var invalidOverlay = overlay
      invalidOverlay["formatVersion"] = version
      var invalidJournal = journal
      invalidJournal["formatVersion"] = version
      let overlayData = try JSONSerialization.data(withJSONObject: invalidOverlay)
      let journalData = try JSONSerialization.data(withJSONObject: invalidJournal)
      #expect(throws: (any Error).self) {
        try JSONDecoder().decode(TimelineCacheOverlay.self, from: overlayData).validate()
      }
      #expect(throws: (any Error).self) {
        try JSONDecoder().decode(TimelineCacheOverlayJournalRecord.self, from: journalData)
      }
    }
  }
  @Test func observedProjectionsStayInMemoryAndAreBounded() throws {
    let account = AccountID(userID: "synthetic-observer")
    var overlay = TimelineCacheOverlay(account: account)
    let limit = TimelineCacheOverlay.maximumObservedPosts
    for index in 0...limit {
      overlay.confirm(
        ConfirmedPostInteraction(
          action: .like,
          projection: PostProjection(
            post: PostRecord(id: PostIdentity(postID: "observed-\(index)")),
            viewer: ViewerState(account: account))))
    }
    #expect(overlay.observedPosts.count <= limit)
    #expect(overlay.observedPosts[PostIdentity(postID: "observed-\(limit)")] != nil)
    #expect(overlay.observedPosts[PostIdentity(postID: "observed-0")] == nil)
    let data = try JSONEncoder().encode(overlay)
    let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(root["observedPosts"] == nil && (root["interactions"] as? [Any])?.isEmpty == false)
    let restored = try JSONDecoder().decode(TimelineCacheOverlay.self, from: data)
    #expect(restored.observedPosts.isEmpty && restored.interactions.count == limit + 1)
  }
  @Test func crossAccountJournalsCannotChangeTheNewOwnersFacts() throws {
    var overlay = TimelineCacheOverlay(account: .init(userID: "different-owner"))
    #expect(throws: (any Error).self) {
      try TimelineCacheOverlayJournalRecord.replay(fixture("journal"), into: &overlay)
    }
    #expect(overlay.revision == 0 && overlay.ownProfile == nil && overlay.interactions.isEmpty)
  }
}
