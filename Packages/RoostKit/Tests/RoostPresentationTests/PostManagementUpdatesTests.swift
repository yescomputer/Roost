import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

struct PostManagementUpdatesTests {
  private let account = AccountRef(id: AccountID(userID: "self-user"), sessionGeneration: 1)
  private let post = PostIdentity(postID: "post-new")

  @Test func recheckSchedulesAtFiveAndTwentySecondsAndStopsAfterMaxAttempts() {
    let origin = ContinuousClock.now
    var tracker = ProfileRecheckTracker()
    tracker.record(.present(post), at: origin)

    // Initial immediate reload at t=0.5s does not consume the 5s slot.
    #expect(
      tracker.evaluate(
        now: origin + .seconds(1), isVisible: true, isForeground: true, isSatisfied: false,
        isLoading: false, isOffline: false, shouldStop: false,
        lastRefreshStartedAt: origin + .milliseconds(500))
        == .wait(.seconds(4)))

    // Hidden or backgrounded never requests, and offline never accelerates.
    #expect(
      tracker.evaluate(
        now: origin + .seconds(5), isVisible: false, isForeground: true, isSatisfied: false,
        isLoading: false, isOffline: false, shouldStop: false, lastRefreshStartedAt: nil)
        == .idle)
    #expect(
      tracker.evaluate(
        now: origin + .seconds(5), isVisible: true, isForeground: false, isSatisfied: false,
        isLoading: false, isOffline: false, shouldStop: false, lastRefreshStartedAt: nil)
        == .idle)
    #expect(
      tracker.evaluate(
        now: origin + .seconds(5), isVisible: true, isForeground: true, isSatisfied: false,
        isLoading: false, isOffline: true, shouldStop: false, lastRefreshStartedAt: nil)
        == .idle)

    // First recheck fires at t=5s.
    #expect(
      tracker.evaluate(
        now: origin + .seconds(5), isVisible: true, isForeground: true, isSatisfied: false,
        isLoading: false, isOffline: false, shouldStop: false, lastRefreshStartedAt: nil)
        == .reloadNow)
    tracker.markReloadTriggered(at: origin + .seconds(5))

    // Failure or still-missing at t=6s waits until t=20s without accelerating.
    #expect(
      tracker.evaluate(
        now: origin + .seconds(6), isVisible: true, isForeground: true, isSatisfied: false,
        isLoading: false, isOffline: false, shouldStop: false,
        lastRefreshStartedAt: origin + .seconds(5))
        == .wait(.seconds(14)))

    // Second recheck fires at t=20s and clears pending state (bounded to 2 attempts).
    #expect(
      tracker.evaluate(
        now: origin + .seconds(20), isVisible: true, isForeground: true, isSatisfied: false,
        isLoading: false, isOffline: false, shouldStop: false,
        lastRefreshStartedAt: origin + .seconds(5))
        == .reloadNow)
    tracker.markReloadTriggered(at: origin + .seconds(20))
    #expect(tracker.pending == nil)
    #expect(
      tracker.evaluate(
        now: origin + .seconds(60), isVisible: true, isForeground: true, isSatisfied: false,
        isLoading: false, isOffline: false, shouldStop: false, lastRefreshStartedAt: nil)
        == .idle)
  }

  @Test func recheckRunsOnceOnLateReturnAndStopsOnSatisfactionCooldownOrManualRefresh() {
    let origin = ContinuousClock.now

    // Returning at t=30s (past both 5s and 20s) fires exactly once instead of back-to-back twice.
    var late = ProfileRecheckTracker()
    late.record(.present(post), at: origin)
    #expect(
      late.evaluate(
        now: origin + .seconds(30), isVisible: true, isForeground: true, isSatisfied: false,
        isLoading: false, isOffline: false, shouldStop: false, lastRefreshStartedAt: nil)
        == .reloadNow)
    late.markReloadTriggered(at: origin + .seconds(30))
    #expect(late.pending == nil)

    // Returning at t=12s (past 5s, before 20s) fires once and leaves the 20s slot intact.
    var mid = ProfileRecheckTracker()
    mid.record(.present(post), at: origin)
    #expect(
      mid.evaluate(
        now: origin + .seconds(12), isVisible: true, isForeground: true, isSatisfied: false,
        isLoading: false, isOffline: false, shouldStop: false, lastRefreshStartedAt: nil)
        == .reloadNow)
    mid.markReloadTriggered(at: origin + .seconds(12))
    #expect(
      mid.evaluate(
        now: origin + .seconds(13), isVisible: true, isForeground: true, isSatisfied: false,
        isLoading: false, isOffline: false, shouldStop: false,
        lastRefreshStartedAt: origin + .seconds(12))
        == .wait(.seconds(7)))

    // Manual refresh at t=10s consumes the 5s slot without firing another read immediately.
    var manual = ProfileRecheckTracker()
    manual.record(.present(post), at: origin)
    #expect(
      manual.evaluate(
        now: origin + .seconds(11), isVisible: true, isForeground: true, isSatisfied: false,
        isLoading: false, isOffline: false, shouldStop: false,
        lastRefreshStartedAt: origin + .seconds(10))
        == .wait(.seconds(9)))

    // Satisfied clears immediately.
    #expect(
      manual.evaluate(
        now: origin + .seconds(12), isVisible: true, isForeground: true, isSatisfied: true,
        isLoading: false, isOffline: false, shouldStop: false, lastRefreshStartedAt: nil)
        == .idle)
    #expect(manual.pending == nil)

    // Cooldown / session invalidation / rate limit clears immediately.
    var stopped = ProfileRecheckTracker()
    stopped.record(.present(post), at: origin)
    #expect(
      stopped.evaluate(
        now: origin + .seconds(5), isVisible: true, isForeground: true, isSatisfied: false,
        isLoading: false, isOffline: false, shouldStop: true, lastRefreshStartedAt: nil)
        == .idle)
    #expect(stopped.pending == nil)
  }

  @Test @MainActor func updatesTrackTargetsIgnoreCommunityAndDropOnAccountChange() {
    let origin = ContinuousClock.now
    let updates = PostManagementUpdates(now: { origin })
    updates.retain([account])

    // Community posts must not schedule a profile recheck.
    let communityPost = PostIdentity(postID: "post-community")
    updates.published(
      communityPost,
      target: .community(CommunityDraftTarget(id: "comm-1", name: "Swift", broadcast: false)),
      owner: account)
    #expect(updates.pendingProfileRecheck(owner: account, section: .posts) == nil)
    #expect(updates.pendingProfileRecheck(owner: account, section: .replies) == nil)

    // New post and quote track .posts; reply tracks .replies.
    let replyPost = PostIdentity(postID: "post-reply")
    let parent = PostIdentity(postID: "post-parent")
    updates.published(post, target: .newPost, owner: account)
    updates.published(replyPost, target: .reply(parent), owner: account)
    #expect(
      updates.pendingProfileRecheck(owner: account, section: .posts)?.expectation == .present(post))
    #expect(
      updates.pendingProfileRecheck(owner: account, section: .replies)?.expectation
        == .present(replyPost))

    // Deleting a pending post replaces it with an .absent expectation.
    updates.deleted(post, replyTo: nil, quote: nil, owner: account)
    #expect(
      updates.pendingProfileRecheck(owner: account, section: .posts)?.expectation == .absent(post))

    // Session or account change removes stale rechecks.
    let nextSession = AccountRef(id: account.id, sessionGeneration: 2)
    updates.retain([nextSession])
    #expect(updates.pendingProfileRecheck(owner: account, section: .posts) == nil)
    #expect(updates.pendingProfileRecheck(owner: account, section: .replies) == nil)
  }
}
