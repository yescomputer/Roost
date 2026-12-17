import RoostDomain
import RoostIdentity
import SwiftUI

/// Distinct empty and restriction states for a post's Likes directory.
nonisolated enum PostLikesEmptyState: Sendable, Equatable {
  case authorOnly
  case empty
  case failed(TimelineFailure)
  case unavailable

  static func classify(
    query: QueryIdentity,
    refreshFailure: TimelineFailure?,
    pagePhase: TimelinePagePhase,
    entriesRemain: Bool,
    isAuthorKnown: Bool? = nil
  ) -> Self? {
    guard query.timeline == .postInteractions, query.child == "likes" else { return nil }
    if isAuthorKnown == false || refreshFailure == .accountAccess {
      return .authorOnly
    }
    if refreshFailure == .unavailable {
      return .unavailable
    }
    if let refreshFailure {
      return .failed(refreshFailure)
    }
    if case .failed = pagePhase {
      return .failed(.transport)
    }
    if entriesRemain {
      return .unavailable
    }
    return .empty
  }
}

struct PostLikesEmptyStateView: View {
  let state: PostLikesEmptyState
  let retry: () -> Void
  let retryDisabled: Bool

  var body: some View {
    Group {
      if case .failed(let failure) = state {
        PageState(
          failure: Text(title), description: Text(description),
          retry: TimelinePageView.canRetry(failure)
            ? RetryAction(disabled: retryDisabled, identifier: "timeline-retry", perform: retry)
            : nil)
      } else {
        PageState(empty: Text(title), systemImage: symbol, description: Text(description))
      }
    }
    .accessibilityIdentifier(identifier)
  }

  private var title: LocalizedStringKey {
    switch state {
    case .authorOnly: "Likes are private"
    case .empty: "No likes yet"
    case .failed: "Could not load likes"
    case .unavailable: "Likes list unavailable"
    }
  }

  private var description: LocalizedStringKey {
    switch state {
    case .authorOnly: "Only the author can see who liked this post."
    case .empty: "People who like this post appear here."
    case .failed(let failure): TimelineFailureLabel.key(failure)
    case .unavailable: "The likes list for this post isn’t available right now."
    }
  }

  private var symbol: String {
    switch state {
    case .authorOnly: "lock.fill"
    case .empty: "heart"
    case .failed, .unavailable: "heart.slash"
    }
  }

  private var identifier: String {
    switch state {
    case .authorOnly: "likes-empty-author-only"
    case .empty: "likes-empty-none"
    case .failed: "likes-empty-failed"
    case .unavailable: "likes-empty-unavailable"
    }
  }
}
