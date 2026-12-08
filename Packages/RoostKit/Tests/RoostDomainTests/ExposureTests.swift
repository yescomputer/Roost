import Foundation
import RoostDomain
import RoostIdentity
import Testing

struct ExposureTests {
  private let owner = AccountRef(id: AccountID(userID: "fixture"), sessionGeneration: 1)
  private func occurrence(_ post: String, sort: String = "opaque") -> OccurrenceIdentity {
    OccurrenceIdentity(
      entry: EntryIdentity(
        query: QueryIdentity(account: owner.id, timeline: .home), entryID: "entry-" + post),
      post: PostIdentity(postID: post), sortIndex: sort)
  }
  @Test func test_TIMELINE_09_prefetchIsNotExposureAndReusedSlotsEndOldObservation() throws {
    var tracker = ExposureTracker(minimumVisibleDuration: .seconds(1))
    let slot = UUID()
    let start = ContinuousClock.now
    let first = try tracker.bind(
      slotID: slot, owner: owner, occurrence: occurrence("A"), now: start)
    #expect(first.events.isEmpty)
    #expect(tracker.tick(token: first.token, now: start.advanced(by: .seconds(2))).isEmpty)
    let began = tracker.visibility(true, token: first.token, now: start)
    #expect(began.count == 1)
    #expect(tracker.tick(token: first.token, now: start.advanced(by: .milliseconds(500))).isEmpty)
    let replacement = try tracker.bind(
      slotID: slot, owner: owner, occurrence: occurrence("B"),
      now: start.advanced(by: .milliseconds(600)))
    #expect(replacement.events.count == 1)
    guard case .ended(let ended, _, _) = replacement.events.first else {
      Issue.record("Old episode should end before replacement")
      return
    }
    #expect(ended == first.token)
    #expect(tracker.tick(token: first.token, now: start.advanced(by: .seconds(3))).isEmpty)
    #expect(tracker.visibility(false, token: first.token).isEmpty)
    _ = tracker.visibility(true, token: replacement.token, now: start.advanced(by: .seconds(1)))
    let recorded = tracker.tick(token: replacement.token, now: start.advanced(by: .seconds(2)))
    guard case .observed(let observation) = recorded.first else {
      Issue.record("Visible B qualifies")
      return
    }
    #expect(observation.occurrence.post.postID == "B")
    #expect(tracker.tick(token: replacement.token, now: start.advanced(by: .seconds(3))).isEmpty)
    let endedB = tracker.unbind(replacement.token, now: start.advanced(by: .seconds(3)))
    #expect(endedB.count == 1)
    #expect(tracker.tick(token: replacement.token, now: start.advanced(by: .seconds(4))).isEmpty)
  }

  @Test func offscreenAndSceneSuspensionFinishQualifiedEpisodesOnlyOnce() throws {
    var tracker = ExposureTracker(minimumVisibleDuration: .seconds(1))
    let start = ContinuousClock.now
    let token = try tracker.bind(
      slotID: UUID(), owner: owner, occurrence: occurrence("A"), now: start
    ).token
    _ = tracker.visibility(true, token: token, now: start)
    let ended = tracker.visibility(false, token: token, now: start.advanced(by: .seconds(2)))
    #expect(ended.count == 2)
    guard case .observed(let first) = ended.first else {
      Issue.record("Qualified episode missing")
      return
    }
    #expect(tracker.visibility(false, token: token).isEmpty)
    _ = tracker.visibility(true, token: token, now: start.advanced(by: .seconds(3)))
    let suspended = tracker.endAll(now: start.advanced(by: .seconds(5)))
    guard case .observed(let second) = suspended.first else {
      Issue.record("Second episode missing")
      return
    }
    #expect(first.id != second.id)
    #expect(tracker.tick(token: token, now: start.advanced(by: .seconds(6))).isEmpty)
  }

  @Test func sortPositionAndAccountGenerationArePartOfPresentationOwnership() throws {
    var tracker = ExposureTracker()
    let slot = UUID()
    let original = try tracker.bind(
      slotID: slot, owner: owner, occurrence: occurrence("same", sort: "one"))
    let moved = try tracker.bind(
      slotID: slot, owner: owner, occurrence: occurrence("same", sort: "two"))
    #expect(original.token.id != moved.token.id)
    let changedOwner = AccountRef(id: owner.id, sessionGeneration: 2)
    let current = try tracker.bind(
      slotID: slot, owner: changedOwner, occurrence: moved.token.occurrence)
    #expect(current.token.id != moved.token.id)
    #expect(tracker.visibility(true, token: moved.token).isEmpty)
    #expect(throws: OwnershipError.self) {
      try tracker.bind(
        slotID: slot, owner: AccountRef(id: AccountID(userID: "other"), sessionGeneration: 1),
        occurrence: occurrence("same"))
    }
  }
}
