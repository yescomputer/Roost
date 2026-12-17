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
  @Test func otherOrMalformedOverlayVersionsAreRejected() throws {
    let overlay = try #require(
      JSONSerialization.jsonObject(with: fixture("json")) as? [String: Any])
    for version: Any in [2, 4, 0, "3", true, NSNull()] {
      var invalidOverlay = overlay
      invalidOverlay["formatVersion"] = version
      let overlayData = try JSONSerialization.data(withJSONObject: invalidOverlay)
      #expect(throws: (any Error).self) {
        try JSONDecoder().decode(TimelineCacheOverlay.self, from: overlayData).validate()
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
}
