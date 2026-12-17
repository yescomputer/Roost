public import Observation
import RoostDomain
package import RoostIdentity
import SwiftUI

@MainActor @Observable public final class PostManagementUpdates {
  private var owners: Set<AccountRef> = []
  private var posts: [AccountRef: [PostIdentity: UInt64]] = [:]
  private var profiles: [AccountRef: UInt64] = [:]
  private var replies: [AccountRef: [PostIdentity: PostIdentity]] = [:]
  private var profileRechecks: [AccountRef: [ProfileRecheckSection: ProfileRecheckTracker]] = [:]
  @ObservationIgnored private let now: () -> ContinuousClock.Instant
  public init(now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }) {
    self.now = now
  }
  func confirm(_ post: PostIdentity, owner: AccountRef, profileChanged: Bool) {
    guard owners.contains(owner) else { return }
    posts[owner, default: [:]][post, default: 0] &+= 1
    if profileChanged { profiles[owner, default: 0] &+= 1 }
  }
  func published(_ post: PostIdentity, target: DraftTarget, owner: AccountRef) {
    guard owners.contains(owner) else { return }
    switch target {
    case .reply(let parent):
      replies[owner, default: [:]][parent] = post
      confirm(parent, owner: owner, profileChanged: true)
      recordProfileRecheck(.present(post), section: .replies, owner: owner)
    case .quote(let parent):
      confirm(parent, owner: owner, profileChanged: true)
      recordProfileRecheck(.present(post), section: .posts, owner: owner)
    case .newPost:
      profiles[owner, default: 0] &+= 1
      recordProfileRecheck(.present(post), section: .posts, owner: owner)
    case .community:
      // Community posts may not appear on the author's profile timeline, so do not schedule
      // follow-up profile rechecks for them.
      profiles[owner, default: 0] &+= 1
    }
  }
  func deleted(
    _ post: PostIdentity, replyTo: PostIdentity?, quote: PostIdentity?, owner: AccountRef
  ) {
    guard owners.contains(owner) else { return }
    replies[owner] = replies[owner]?.filter { $0.value != post && $0.key != post }
    for id in Set([post, replyTo, quote].compactMap { $0 }) {
      confirm(id, owner: owner, profileChanged: false)
    }
    profiles[owner, default: 0] &+= 1
    for section in ProfileRecheckSection.allCases {
      profileRechecks[owner]?[section]?.cancel(ifWaitingFor: post)
    }
    let section: ProfileRecheckSection = replyTo == nil ? .posts : .replies
    recordProfileRecheck(.absent(post), section: section, owner: owner)
  }
  private func recordProfileRecheck(
    _ expectation: ProfileRecheckExpectation, section: ProfileRecheckSection, owner: AccountRef
  ) {
    var tracker = profileRechecks[owner]?[section] ?? ProfileRecheckTracker()
    tracker.record(expectation, at: now())
    profileRechecks[owner, default: [:]][section] = tracker
  }
  func pendingProfileRecheck(
    owner: AccountRef, section: ProfileRecheckSection
  ) -> ProfileRecheckTracker.Pending? {
    profileRechecks[owner]?[section]?.pending
  }
  func pendingPresentPost(for section: ProfileRecheckSection?, owner: AccountRef) -> PostIdentity? {
    guard let section,
      let pending = profileRechecks[owner]?[section]?.pending,
      case .present(let post) = pending.expectation
    else { return nil }
    return post
  }
  func evaluateProfileRecheck(
    owner: AccountRef,
    section: ProfileRecheckSection,
    isVisible: Bool,
    isForeground: Bool,
    isSatisfied: Bool,
    isLoading: Bool,
    isOffline: Bool,
    shouldStop: Bool,
    lastRefreshStartedAt: ContinuousClock.Instant?
  ) -> ProfileRecheckDecision {
    guard var tracker = profileRechecks[owner]?[section] else { return .idle }
    let decision = tracker.evaluate(
      now: now(), isVisible: isVisible, isForeground: isForeground, isSatisfied: isSatisfied,
      isLoading: isLoading, isOffline: isOffline, shouldStop: shouldStop,
      lastRefreshStartedAt: lastRefreshStartedAt)
    if tracker.pending == nil {
      profileRechecks[owner]?[section] = nil
    } else if profileRechecks[owner]?[section] != tracker {
      profileRechecks[owner]?[section] = tracker
    }
    return decision
  }
  func markProfileRecheckTriggered(owner: AccountRef, section: ProfileRecheckSection) {
    guard var tracker = profileRechecks[owner]?[section] else { return }
    tracker.markReloadTriggered(at: now())
    if tracker.pending == nil {
      profileRechecks[owner]?[section] = nil
    } else {
      profileRechecks[owner]?[section] = tracker
    }
  }
  func publishedReply(
    for query: QueryIdentity, owner: AccountRef, isVisible: (PostIdentity) -> Bool
  ) -> PostIdentity? {
    guard query.account == owner.id, query.timeline == .post, let id = query.owner,
      let reply = replies[owner]?[PostIdentity(postID: id)], !isVisible(reply)
    else { return nil }
    return reply
  }
  func publishedReply(for query: QueryIdentity, owner: AccountRef, visible: Set<PostIdentity>)
    -> PostIdentity?
  {
    publishedReply(for: query, owner: owner) { visible.contains($0) }
  }
  func version(_ query: QueryIdentity, owner: AccountRef) -> UInt64 {
    guard query.account == owner.id else { return 0 }
    if query.timeline == .user {
      return query.owner == owner.id.userID ? profiles[owner] ?? 0 : 0
    }
    if query.timeline == .userName { return profiles[owner] ?? 0 }
    guard [TimelineKind.post, .hiddenReplies].contains(query.timeline), let id = query.owner else {
      return 0
    }
    return posts[owner]?[PostIdentity(postID: id)] ?? 0
  }
  package func retain(_ owners: Set<AccountRef>) {
    self.owners = owners
    posts = posts.filter { owners.contains($0.key) }
    profiles = profiles.filter { owners.contains($0.key) }
    replies = replies.filter { owners.contains($0.key) }
    profileRechecks = profileRechecks.filter { owners.contains($0.key) }
  }
}

/// Profile sections where a newly published or deleted post is expected to reconcile.
nonisolated enum ProfileRecheckSection: Hashable, Sendable, CaseIterable {
  case posts
  case replies

  static func forOwnProfile(
    query: QueryIdentity, account: AccountRef, showsAccount: Bool
  ) -> ProfileRecheckSection? {
    guard query.account == account.id else { return nil }
    switch query.timeline {
    case .user:
      guard query.owner == account.id.userID else { return nil }
    case .userName:
      guard showsAccount else { return nil }
    default:
      return nil
    }
    switch query.child {
    case nil: return .posts
    case ProfileSection.replies.rawValue: return .replies
    default: return nil
    }
  }
}

nonisolated enum ProfileRecheckExpectation: Equatable, Sendable {
  case present(PostIdentity)
  case absent(PostIdentity)
}

nonisolated enum ProfileRecheckDecision: Equatable, Sendable {
  case idle
  case wait(Duration)
  case reloadNow
}

/// Bounded follow-up recheck schedule for X read-after-write lag on the author's own profile.
/// Schedules at most `delays.count` rechecks (default: 5 s and 20 s after confirmation), never
/// fires while hidden or backgrounded, never accelerates on failure or offline state, and stops
/// once the expected change is visible, a refresh covered the slot, or access/rate-limit stops it.
nonisolated struct ProfileRecheckTracker: Equatable, Sendable {
  static let defaultDelays: [Duration] = [.seconds(5), .seconds(20)]

  struct Pending: Equatable, Sendable {
    let expectation: ProfileRecheckExpectation
    let recordedAt: ContinuousClock.Instant
    var nextDelayIndex: Int = 0
  }

  let delays: [Duration]
  private(set) var pending: Pending?

  init(delays: [Duration] = Self.defaultDelays) {
    self.delays = delays
  }

  mutating func record(
    _ expectation: ProfileRecheckExpectation, at now: ContinuousClock.Instant
  ) {
    pending = Pending(expectation: expectation, recordedAt: now, nextDelayIndex: 0)
  }

  mutating func cancel(ifWaitingFor post: PostIdentity) {
    guard let pending, case .present(post) = pending.expectation else { return }
    self.pending = nil
  }

  mutating func evaluate(
    now: ContinuousClock.Instant,
    isVisible: Bool,
    isForeground: Bool,
    isSatisfied: Bool,
    isLoading: Bool,
    isOffline: Bool,
    shouldStop: Bool,
    lastRefreshStartedAt: ContinuousClock.Instant?
  ) -> ProfileRecheckDecision {
    guard var current = pending else { return .idle }
    if isSatisfied || shouldStop {
      pending = nil
      return .idle
    }
    // A refresh started at or after a scheduled slot already checked that window.
    if let lastRefreshStartedAt {
      while current.nextDelayIndex < delays.count,
        current.recordedAt.advanced(by: delays[current.nextDelayIndex]) <= lastRefreshStartedAt
      {
        current.nextDelayIndex += 1
      }
      pending = current
    }
    guard current.nextDelayIndex < delays.count else {
      pending = nil
      return .idle
    }
    guard isVisible, isForeground, !isLoading, !isOffline else {
      return .idle
    }
    let dueAt = current.recordedAt.advanced(by: delays[current.nextDelayIndex])
    if now >= dueAt {
      return .reloadNow
    }
    return .wait(now.duration(to: dueAt))
  }

  mutating func markReloadTriggered(at now: ContinuousClock.Instant) {
    guard var current = pending else { return }
    while current.nextDelayIndex < delays.count,
      current.recordedAt.advanced(by: delays[current.nextDelayIndex]) <= now
    {
      current.nextDelayIndex += 1
    }
    pending = current.nextDelayIndex < delays.count ? current : nil
  }
}

struct OwnProfileRecheckModifier: ViewModifier {
  private struct Trigger: Equatable {
    let query: QueryIdentity
    let account: AccountRef
    let section: ProfileRecheckSection
    let pending: ProfileRecheckTracker.Pending
    let isVisible: Bool
    let isForeground: Bool
    let isReady: Bool
    let isLoading: Bool
    let isOffline: Bool
    let shouldStop: Bool
    let rowsRevision: UInt64
    let lastRefreshStartedAt: ContinuousClock.Instant?
  }

  let query: QueryIdentity
  let account: AccountRef
  let showsAccount: Bool
  let updates: PostManagementUpdates?
  let model: TimelinePageModel
  let isVisible: Bool
  let isForeground: Bool
  let isOffline: Bool
  let refreshFailure: TimelineFailure?
  let sessionRecoveryActive: Bool

  private var trigger: Trigger? {
    guard let updates,
      let section = ProfileRecheckSection.forOwnProfile(
        query: query, account: account, showsAccount: showsAccount),
      let pending = updates.pendingProfileRecheck(owner: account, section: section)
    else { return nil }
    let isReady = model.phase == .ready
    let isLoading =
      !isReady || model.awaitingRefresh || model.state?.loads[.refresh].isLoading == true
    let stopsOnFailure =
      refreshFailure.map {
        [
          TimelineFailure.accountAccess, .verification, .unavailable, .rateLimited, .localThrottle,
        ].contains($0)
      } ?? false
    return Trigger(
      query: query, account: account, section: section, pending: pending,
      isVisible: isVisible, isForeground: isForeground, isReady: isReady, isLoading: isLoading,
      isOffline: isOffline,
      shouldStop: stopsOnFailure || sessionRecoveryActive || model.cooldown.waiting,
      rowsRevision: model.rowsRevision,
      lastRefreshStartedAt: model.state?.lastRefresh?.startedAt)
  }

  func body(content: Content) -> some View {
    content.task(id: trigger) {
      guard let trigger, let updates, model.owns(query: query, account: account) else { return }
      while !Task.isCancelled {
        let isSatisfied: Bool
        switch trigger.pending.expectation {
        case .present(let post):
          isSatisfied =
            trigger.isReady && TimelinePageView.containsAvailablePost(post, in: model.rows)
        case .absent(let post):
          isSatisfied =
            trigger.isReady && !trigger.isLoading
            && !TimelinePageView.containsAvailablePost(post, in: model.rows)
        }
        let decision = updates.evaluateProfileRecheck(
          owner: account, section: trigger.section, isVisible: trigger.isVisible,
          isForeground: trigger.isForeground, isSatisfied: isSatisfied,
          isLoading: trigger.isLoading, isOffline: trigger.isOffline,
          shouldStop: trigger.shouldStop, lastRefreshStartedAt: trigger.lastRefreshStartedAt)
        switch decision {
        case .idle:
          return
        case .wait(let delay):
          try? await Task.sleep(for: delay)
        case .reloadNow:
          let suppressPost: PostIdentity? =
            if case .present(let post) = trigger.pending.expectation { post } else { nil }
          updates.markProfileRecheckTriggered(owner: account, section: trigger.section)
          model.reload(suppressingNewPost: suppressPost)
          return
        }
      }
    }
  }
}

/// A retained navigation page can miss observation callbacks while covered. Compare its
/// last consumed revision again on return, without borrowing another page or session's state.
struct PostManagementPageRevision {
  private var query: QueryIdentity?
  private var owner: AccountRef?
  private var version: UInt64?

  mutating func changed(query: QueryIdentity, owner: AccountRef, version: UInt64) -> Bool {
    let changed = self.query == query && self.owner == owner && self.version != version
    self.query = query
    self.owner = owner
    self.version = version
    return changed
  }
}
