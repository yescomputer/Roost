import Foundation
import RoostDomain
import RoostIdentity

/// Cell rendering path chosen for a single timeline list item.
nonisolated enum TimelineCellKind: Equatable, Sendable {
  case nativePost
  case hosted
}

/// Feature gates describing which post attachments the native cell currently renders.
nonisolated struct TimelineNativeRowCapabilities: Equatable, Sendable {
  let supportsMedia: Bool
  let supportsQuote: Bool
  let supportsLinkCard: Bool

  static let textOnly = Self(supportsMedia: false, supportsQuote: false, supportsLinkCard: false)
  static let full = Self(supportsMedia: true, supportsQuote: true, supportsLinkCard: true)
}

/// Reason why a timeline row was routed to the native post cell or kept on the hosted SwiftUI cell.
nonisolated enum TimelineNativeEligibilityReason: Equatable, Sendable {
  case eligible
  case accessibilityDynamicType
  case nonFullSection
  case mediaGrid
  case multipleChildren
  case moduleHeaderOrFooter
  case windowGap
  case nonPostChild
  case unavailablePost
  case readOnlyHistory
  case detailFocalPost
  case filteredCollapsed
  case article
  case disclosure
  case editHistoryAction
  case recommendationFeedbackControls
  case pollCard
  case unsupportedCard
  case mediaUnsupported
  case mediaAttribution
  case quoteUnsupported
  case linkCardUnsupported
}

/// UIKit-free classifier deciding whether a `TimelineEntryRow` uses the native `UICollectionViewCell`
/// or stays on `UIHostingConfiguration`.
///
/// An item's classification is purely a function of its current row snapshot, page context, and
/// display/feedback state; when any input flips (for example submitting For You feedback, switching
/// to accessibility text sizes, or a post becoming unavailable), the controller switches the cell
/// class cleanly without carrying stale state or jumping position.
nonisolated enum TimelineNativeRowEligibility {
  static func classify(
    row: TimelineEntryRow,
    query: QueryIdentity,
    section: TimelineRowSection = .full,
    mediaGrid: Bool = false,
    showsWindowGaps: Bool = true,
    revealedPosts: Set<String> = [],
    isAccessibilitySize: Bool = false,
    editHistoryAvailable: Bool = false,
    hasActiveFeedbackControls: Bool = false,
    capabilities: TimelineNativeRowCapabilities = .full
  ) -> (kind: TimelineCellKind, reason: TimelineNativeEligibilityReason) {
    if isAccessibilitySize {
      return (.hosted, .accessibilityDynamicType)
    }
    if section != .full {
      return (.hosted, .nonFullSection)
    }
    if mediaGrid {
      return (.hosted, .mediaGrid)
    }
    guard row.children.count == 1, let child = row.children.first else {
      return (.hosted, .multipleChildren)
    }
    if row.moduleTitle != nil || (row.connectsPeople == true && query.timeline != .connectPeople) {
      return (.hosted, .moduleHeaderOrFooter)
    }
    if showsWindowGaps && !row.windowGaps.isEmpty {
      return (.hosted, .windowGap)
    }
    guard case .post(let post) = child.content else {
      return (.hosted, .nonPostChild)
    }
    if !post.available {
      return (.hosted, .unavailablePost)
    }
    if post.readOnlyHistory {
      return (.hosted, .readOnlyHistory)
    }
    if query.timeline == .post && post.id?.postID == query.owner {
      return (.hosted, .detailFocalPost)
    }
    if post.filtered != nil, let id = post.id, !revealedPosts.contains(id.postID) {
      return (.hosted, .filteredCollapsed)
    }
    if post.article != nil {
      return (.hosted, .article)
    }
    if post.disclosure != nil {
      return (.hosted, .disclosure)
    }
    if editHistoryAvailable && post.editHistory?.versions.last != nil {
      return (.hosted, .editHistoryAction)
    }
    if hasActiveFeedbackControls {
      return (.hosted, .recommendationFeedbackControls)
    }
    if let card = post.card {
      if card.kind == .poll {
        return (.hosted, .pollCard)
      }
      if !capabilities.supportsLinkCard {
        return (.hosted, .linkCardUnsupported)
      }
      if card.kind == .audioSpace || card.kind == .broadcast {
        return (.hosted, .unsupportedCard)
      }
    }
    if !post.media.isEmpty {
      if !capabilities.supportsMedia {
        return (.hosted, .mediaUnsupported)
      }
      if post.media.contains(where: { ($0.taggedUsers?.isEmpty == false) || $0.sourceVideo != nil })
      {
        return (.hosted, .mediaAttribution)
      }
    }
    if post.quote != nil && !capabilities.supportsQuote {
      return (.hosted, .quoteUnsupported)
    }
    return (.nativePost, .eligible)
  }

  static func isNativeEligible(
    row: TimelineEntryRow,
    query: QueryIdentity,
    section: TimelineRowSection = .full,
    mediaGrid: Bool = false,
    showsWindowGaps: Bool = true,
    revealedPosts: Set<String> = [],
    isAccessibilitySize: Bool = false,
    editHistoryAvailable: Bool = false,
    hasActiveFeedbackControls: Bool = false,
    capabilities: TimelineNativeRowCapabilities = .full
  ) -> Bool {
    classify(
      row: row,
      query: query,
      section: section,
      mediaGrid: mediaGrid,
      showsWindowGaps: showsWindowGaps,
      revealedPosts: revealedPosts,
      isAccessibilitySize: isAccessibilitySize,
      editHistoryAvailable: editHistoryAvailable,
      hasActiveFeedbackControls: hasActiveFeedbackControls,
      capabilities: capabilities
    ).kind == .nativePost
  }
}
