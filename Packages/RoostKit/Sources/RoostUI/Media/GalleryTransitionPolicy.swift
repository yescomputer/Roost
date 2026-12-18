import CoreGraphics
import Foundation
import RoostDomain
import RoostIdentity

/// Identifies the originating post placement of a gallery presentation so both opening and
/// closing can resolve the zoom anchor for whichever media item is currently selected, and
/// synchronize a multi-media carousel before shrinking back.
@MainActor
struct GalleryZoomOrigin {
  let page: UUID
  let owner: AccountRef
  let entry: EntryIdentity
  let child: String
  let post: PostIdentity
  let rowStateKey: TimelineRowStateKey?
  let carouselMediaIDs: [MediaIdentity]
  weak var scope: ReadingZoomScope?

  init(
    page: UUID,
    owner: AccountRef,
    entry: EntryIdentity,
    child: String,
    post: PostIdentity,
    rowStateKey: TimelineRowStateKey? = nil,
    carouselMediaIDs: [MediaIdentity] = [],
    scope: ReadingZoomScope?
  ) {
    self.page = page
    self.owner = owner
    self.entry = entry
    self.child = child
    self.post = post
    self.rowStateKey = rowStateKey
    self.carouselMediaIDs = carouselMediaIDs
    self.scope = scope
  }

  func mediaIdentity(for mediaID: MediaIdentity) -> ReadingZoomIdentity {
    ReadingZoomIdentity(
      page: page,
      owner: owner,
      entry: entry,
      child: child,
      post: post,
      content: .media(mediaID))
  }

  func matchesOwner(_ owner: AccountRef) -> Bool {
    guard let scope else { return false }
    return scope.owner == owner && self.owner == owner && scope.id == page
  }

  var isScopeValid: Bool {
    scope?.valid == true
  }

  func isValid(for owner: AccountRef, reduceMotion: Bool) -> Bool {
    !reduceMotion && isScopeValid && matchesOwner(owner)
  }
}

/// Platform-independent decisions for UIKit gallery presentation, dynamic zoom-source
/// resolution, carousel synchronization, and unified interactive dismiss gating.
nonisolated enum GalleryTransitionPolicy {
  enum PresentationStyle: Equatable, Sendable {
    case zoom(target: ReadingZoomIdentity)
    case standard
  }

  enum DismissSourceResolution: Equatable, Sendable {
    case zoomTo(ReadingZoomIdentity)
    case fallback
  }

  /// Decides whether opening the gallery uses UIKit's `.zoom` transition or a plain full-screen
  /// presentation (e.g. for deep links, Reduce Motion, invalidated scope, or missing anchor).
  static func presentationStyle(
    originIdentity: ReadingZoomIdentity?,
    scopeMatchesOwner: Bool,
    scopeValid: Bool,
    reduceMotion: Bool,
    anchorAvailable: Bool
  ) -> PresentationStyle {
    guard let originIdentity, !reduceMotion, scopeMatchesOwner, scopeValid, anchorAvailable else {
      return .standard
    }
    return .zoom(target: originIdentity)
  }

  /// Decides which zoom anchor to shrink back into on dismissal, or `.fallback` when the
  /// current item has no valid visible anchor (offscreen, deleted, recycled, scope invalidated,
  /// Reduce Motion, or deep link with no origin).
  static func dismissSource(
    currentTarget: ReadingZoomIdentity?,
    scopeMatchesOwner: Bool,
    scopeValid: Bool,
    reduceMotion: Bool,
    anchorVisibleOnScreen: Bool
  ) -> DismissSourceResolution {
    guard let currentTarget, !reduceMotion, scopeMatchesOwner, scopeValid, anchorVisibleOnScreen
    else {
      return .fallback
    }
    return .zoomTo(currentTarget)
  }

  /// Decides which media item the originating post's horizontal carousel should synchronize to
  /// for the gallery's current selection, or `nil` when no carousel update applies.
  static func carouselSyncTarget(
    selectedMediaID: MediaIdentity,
    carouselMediaIDs: [MediaIdentity],
    scopeMatchesOwner: Bool,
    scopeValid: Bool
  ) -> MediaIdentity? {
    guard scopeMatchesOwner, scopeValid, carouselMediaIDs.count > 1,
      carouselMediaIDs.contains(selectedMediaID)
    else { return nil }
    return selectedMediaID
  }

  /// Decides whether interactive pull-down / zoom dismissal may begin for the current page.
  /// Shared by UIKit's `ZoomOptions.interactiveDismissShouldBegin` and the non-zoom fallback
  /// drag-to-dismiss gesture.
  static func shouldAllowInteractiveDismiss(
    mediaKind: MediaKind,
    isCurrentPhotoZoomed: Bool,
    isHoldingPlaybackRate: Bool,
    isNativeFullScreen: Bool,
    hasPresentedOverlay: Bool
  ) -> Bool {
    guard !hasPresentedOverlay, !isNativeFullScreen else { return false }
    switch mediaKind {
    case .image:
      return !isCurrentPhotoZoomed
    case .video, .animatedGIF:
      return !isHoldingPlaybackRate
    case .unknown:
      return true
    }
  }

  /// Whether the media shows in AVKit's player (a video or an animated GIF).
  static func playsInPlayer(_ mediaKind: MediaKind) -> Bool {
    mediaKind == .video || mediaKind == .animatedGIF
  }

  /// Whether a downward drag on the current page is followed by the gallery's own recognizer
  /// rather than UIKit's zoom swipe: always without the zoom transition, and over a player even
  /// with it, because AVKit prevents gestures outside the player while a finger is on the video.
  static func followsOwnDragDismiss(usesZoomTransition: Bool, mediaKind: MediaKind) -> Bool {
    !usesZoomTransition || playsInPlayer(mediaKind)
  }

  /// Computes the target horizontal `contentOffset.x` to align a carousel item with the leading
  /// edge of its horizontal scroll view (matching SwiftUI's `.leading` scroll anchor).
  static func carouselTargetOffsetX(
    itemMinX: CGFloat,
    itemMaxX: CGFloat,
    contentWidth: CGFloat,
    viewportWidth: CGFloat,
    contentInsetLeft: CGFloat = 0,
    contentInsetRight: CGFloat = 0,
    isRTL: Bool = false
  ) -> CGFloat? {
    guard itemMinX.isFinite, itemMaxX.isFinite, contentWidth.isFinite, viewportWidth.isFinite,
      viewportWidth > 0
    else { return nil }
    let minX = -contentInsetLeft
    let maxX = max(minX, contentWidth - viewportWidth + contentInsetRight)
    let desired = isRTL ? (itemMaxX - viewportWidth) : itemMinX
    return min(maxX, max(minX, desired))
  }

  /// Returns whether an anchor frame (in the reading list's coordinate space) is sufficiently
  /// visible inside the list viewport and any enclosing horizontal scroll clip rect.
  static func isAnchorVisibleOnScreen(
    anchorFrameInList: CGRect,
    visibleListRect: CGRect,
    enclosingClipRect: CGRect? = nil,
    minimumVisibleFraction: CGFloat = 0.05
  ) -> Bool {
    guard anchorFrameInList.width > 0, anchorFrameInList.height > 0,
      visibleListRect.width > 0, visibleListRect.height > 0
    else { return false }
    var effectiveClip = visibleListRect
    if let enclosingClipRect {
      effectiveClip = effectiveClip.intersection(enclosingClipRect)
    }
    guard !effectiveClip.isNull, !effectiveClip.isEmpty else { return false }
    let intersection = anchorFrameInList.intersection(effectiveClip)
    guard !intersection.isNull, !intersection.isEmpty else { return false }
    let anchorArea = anchorFrameInList.width * anchorFrameInList.height
    let visibleArea = intersection.width * intersection.height
    return (visibleArea / anchorArea) >= minimumVisibleFraction
  }
}
