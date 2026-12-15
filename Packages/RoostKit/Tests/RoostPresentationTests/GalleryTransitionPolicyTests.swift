import CoreGraphics
import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

@MainActor
struct GalleryTransitionPolicyTests {
  private let owner = AccountRef(
    id: AccountID(userID: "gallery-policy-reader"), sessionGeneration: 1)
  private let post = PostIdentity(postID: "post-1")

  private func makeOrigin(
    scope: ReadingZoomScope,
    carouselMediaIDs: [MediaIdentity] = [.remote("m1"), .remote("m2"), .remote("m3")]
  ) -> GalleryZoomOrigin {
    let entry = EntryIdentity(
      query: QueryIdentity(account: scope.owner.id, timeline: .home), entryID: "entry-1")
    return GalleryZoomOrigin(
      page: scope.id,
      owner: scope.owner,
      entry: entry,
      child: "child-1",
      post: post,
      rowStateKey: .entry(entry, child: "child-1", placement: .post(post)),
      carouselMediaIDs: carouselMediaIDs,
      scope: scope)
  }

  @Test func presentationStyleSelectsZoomOnlyWhenOriginScopeMotionAndAnchorAreValid() {
    let scope = ReadingZoomScope(owner: owner)
    let origin = makeOrigin(scope: scope)
    let target = origin.mediaIdentity(for: .remote("m1"))

    #expect(
      GalleryTransitionPolicy.presentationStyle(
        originIdentity: target,
        scopeMatchesOwner: true,
        scopeValid: true,
        reduceMotion: false,
        anchorAvailable: true) == .zoom(target: target))

    // Deep link (no origin) falls back to standard presentation.
    #expect(
      GalleryTransitionPolicy.presentationStyle(
        originIdentity: nil,
        scopeMatchesOwner: false,
        scopeValid: false,
        reduceMotion: false,
        anchorAvailable: true) == .standard)

    // Reduce Motion disables zoom presentation.
    #expect(
      GalleryTransitionPolicy.presentationStyle(
        originIdentity: target,
        scopeMatchesOwner: true,
        scopeValid: true,
        reduceMotion: true,
        anchorAvailable: true) == .standard)

    // Invalidated scope, owner mismatch, or unavailable anchor disables zoom presentation.
    #expect(
      GalleryTransitionPolicy.presentationStyle(
        originIdentity: target,
        scopeMatchesOwner: true,
        scopeValid: false,
        reduceMotion: false,
        anchorAvailable: true) == .standard)
    #expect(
      GalleryTransitionPolicy.presentationStyle(
        originIdentity: target,
        scopeMatchesOwner: false,
        scopeValid: true,
        reduceMotion: false,
        anchorAvailable: true) == .standard)
    #expect(
      GalleryTransitionPolicy.presentationStyle(
        originIdentity: target,
        scopeMatchesOwner: true,
        scopeValid: true,
        reduceMotion: false,
        anchorAvailable: false) == .standard)
  }

  @Test func dismissSourceResolvesCurrentVisibleItemOrFallsBackCleanly() {
    let scope = ReadingZoomScope(owner: owner)
    let origin = makeOrigin(scope: scope)
    let third = origin.mediaIdentity(for: .remote("m3"))

    // Current item visible on screen zooms back to item 3.
    #expect(
      GalleryTransitionPolicy.dismissSource(
        currentTarget: third,
        scopeMatchesOwner: origin.matchesOwner(owner),
        scopeValid: origin.isScopeValid,
        reduceMotion: false,
        anchorVisibleOnScreen: true) == .zoomTo(third))

    // Current item offscreen / recycled / scrolled out falls back to plain dismiss.
    #expect(
      GalleryTransitionPolicy.dismissSource(
        currentTarget: third,
        scopeMatchesOwner: origin.matchesOwner(owner),
        scopeValid: origin.isScopeValid,
        reduceMotion: false,
        anchorVisibleOnScreen: false) == .fallback)

    // Reduce Motion turned on while gallery is open falls back to plain dismiss.
    #expect(
      GalleryTransitionPolicy.dismissSource(
        currentTarget: third,
        scopeMatchesOwner: origin.matchesOwner(owner),
        scopeValid: origin.isScopeValid,
        reduceMotion: true,
        anchorVisibleOnScreen: true) == .fallback)

    // Deep link with no origin always falls back.
    #expect(
      GalleryTransitionPolicy.dismissSource(
        currentTarget: nil,
        scopeMatchesOwner: false,
        scopeValid: false,
        reduceMotion: false,
        anchorVisibleOnScreen: true) == .fallback)

    // Scope invalidated (query changed or account switched) falls back.
    scope.invalidate()
    #expect(
      GalleryTransitionPolicy.dismissSource(
        currentTarget: third,
        scopeMatchesOwner: origin.matchesOwner(owner),
        scopeValid: origin.isScopeValid,
        reduceMotion: false,
        anchorVisibleOnScreen: true) == .fallback)

    // Different session generation / account falls back even with a fresh scope.
    let freshScope = ReadingZoomScope(owner: owner)
    let freshOrigin = makeOrigin(scope: freshScope)
    let otherAccount = AccountRef(id: owner.id, sessionGeneration: 2)
    #expect(!freshOrigin.matchesOwner(otherAccount))
    #expect(
      GalleryTransitionPolicy.dismissSource(
        currentTarget: freshOrigin.mediaIdentity(for: .remote("m3")),
        scopeMatchesOwner: freshOrigin.matchesOwner(otherAccount),
        scopeValid: freshOrigin.isScopeValid,
        reduceMotion: false,
        anchorVisibleOnScreen: true) == .fallback)
  }

  @Test func interactiveDismissGatingCoversPhotosVideosGIFsAndOverlays() {
    // Photos: allowed when unzoomed, blocked when zoomed.
    #expect(
      GalleryTransitionPolicy.shouldAllowInteractiveDismiss(
        mediaKind: .image,
        isCurrentPhotoZoomed: false,
        isHoldingPlaybackRate: false,
        isNativeFullScreen: false,
        hasPresentedOverlay: false))
    #expect(
      !GalleryTransitionPolicy.shouldAllowInteractiveDismiss(
        mediaKind: .image,
        isCurrentPhotoZoomed: true,
        isHoldingPlaybackRate: false,
        isNativeFullScreen: false,
        hasPresentedOverlay: false))

    // Video: allowed normally, blocked while holding playback speed or in native fullscreen.
    #expect(
      GalleryTransitionPolicy.shouldAllowInteractiveDismiss(
        mediaKind: .video,
        isCurrentPhotoZoomed: false,
        isHoldingPlaybackRate: false,
        isNativeFullScreen: false,
        hasPresentedOverlay: false))
    #expect(
      !GalleryTransitionPolicy.shouldAllowInteractiveDismiss(
        mediaKind: .video,
        isCurrentPhotoZoomed: false,
        isHoldingPlaybackRate: true,
        isNativeFullScreen: false,
        hasPresentedOverlay: false))
    #expect(
      !GalleryTransitionPolicy.shouldAllowInteractiveDismiss(
        mediaKind: .video,
        isCurrentPhotoZoomed: false,
        isHoldingPlaybackRate: false,
        isNativeFullScreen: true,
        hasPresentedOverlay: false))

    // GIF: allowed normally, blocked if an overlay sheet is open.
    #expect(
      GalleryTransitionPolicy.shouldAllowInteractiveDismiss(
        mediaKind: .animatedGIF,
        isCurrentPhotoZoomed: false,
        isHoldingPlaybackRate: false,
        isNativeFullScreen: false,
        hasPresentedOverlay: false))
    #expect(
      !GalleryTransitionPolicy.shouldAllowInteractiveDismiss(
        mediaKind: .animatedGIF,
        isCurrentPhotoZoomed: false,
        isHoldingPlaybackRate: false,
        isNativeFullScreen: false,
        hasPresentedOverlay: true))
    #expect(
      !GalleryTransitionPolicy.shouldAllowInteractiveDismiss(
        mediaKind: .image,
        isCurrentPhotoZoomed: false,
        isHoldingPlaybackRate: false,
        isNativeFullScreen: false,
        hasPresentedOverlay: true))
  }

  @Test func carouselSyncTargetAndOffsetRespectCarouselMembershipScopeAndRTL() {
    let mediaIDs: [MediaIdentity] = [.remote("m1"), .remote("m2"), .remote("m3")]

    #expect(
      GalleryTransitionPolicy.carouselSyncTarget(
        selectedMediaID: .remote("m3"),
        carouselMediaIDs: mediaIDs,
        scopeMatchesOwner: true,
        scopeValid: true) == .remote("m3"))

    // Media outside the carousel (e.g. an article paragraph photo) does not sync the carousel.
    #expect(
      GalleryTransitionPolicy.carouselSyncTarget(
        selectedMediaID: .remote("article-photo"),
        carouselMediaIDs: mediaIDs,
        scopeMatchesOwner: true,
        scopeValid: true) == nil)

    // Single-media posts and profile media grid tiles have no horizontal carousel to sync.
    #expect(
      GalleryTransitionPolicy.carouselSyncTarget(
        selectedMediaID: .remote("m1"),
        carouselMediaIDs: [.remote("m1")],
        scopeMatchesOwner: true,
        scopeValid: true) == nil)
    #expect(
      GalleryTransitionPolicy.carouselSyncTarget(
        selectedMediaID: .remote("m1"),
        carouselMediaIDs: [],
        scopeMatchesOwner: true,
        scopeValid: true) == nil)

    // Invalidated scope or mismatched owner suppresses carousel sync.
    #expect(
      GalleryTransitionPolicy.carouselSyncTarget(
        selectedMediaID: .remote("m2"),
        carouselMediaIDs: mediaIDs,
        scopeMatchesOwner: true,
        scopeValid: false) == nil)
    #expect(
      GalleryTransitionPolicy.carouselSyncTarget(
        selectedMediaID: .remote("m2"),
        carouselMediaIDs: mediaIDs,
        scopeMatchesOwner: false,
        scopeValid: true) == nil)

    // Horizontal offset alignment (LTR and RTL, clamped to scrollable range).
    #expect(
      GalleryTransitionPolicy.carouselTargetOffsetX(
        itemMinX: 600, itemMaxX: 900, contentWidth: 1200, viewportWidth: 360) == 600)
    #expect(
      GalleryTransitionPolicy.carouselTargetOffsetX(
        itemMinX: 950, itemMaxX: 1200, contentWidth: 1200, viewportWidth: 360) == 840)
    #expect(
      GalleryTransitionPolicy.carouselTargetOffsetX(
        itemMinX: 0, itemMaxX: 300, contentWidth: 1200, viewportWidth: 360, isRTL: true) == 0)
    #expect(
      GalleryTransitionPolicy.carouselTargetOffsetX(
        itemMinX: 900, itemMaxX: 1200, contentWidth: 1200, viewportWidth: 360, isRTL: true) == 840)
    #expect(
      GalleryTransitionPolicy.carouselTargetOffsetX(
        itemMinX: 100, itemMaxX: 200, contentWidth: 1200, viewportWidth: 0) == nil)
  }

  @Test func anchorVisibilityRequiresIntersectionWithViewportAndEnclosingCarouselClip() {
    let viewport = CGRect(x: 0, y: 100, width: 390, height: 700)
    let carouselClip = CGRect(x: 16, y: 200, width: 358, height: 240)

    // On-screen anchor inside both list viewport and carousel clip.
    #expect(
      GalleryTransitionPolicy.isAnchorVisibleOnScreen(
        anchorFrameInList: CGRect(x: 16, y: 200, width: 300, height: 240),
        visibleListRect: viewport,
        enclosingClipRect: carouselClip))

    // Anchor scrolled off horizontally past the carousel clip is not visible.
    #expect(
      !GalleryTransitionPolicy.isAnchorVisibleOnScreen(
        anchorFrameInList: CGRect(x: 420, y: 200, width: 300, height: 240),
        visibleListRect: viewport,
        enclosingClipRect: carouselClip))

    // Anchor scrolled vertically above the list viewport is not visible.
    #expect(
      !GalleryTransitionPolicy.isAnchorVisibleOnScreen(
        anchorFrameInList: CGRect(x: 16, y: -300, width: 300, height: 240),
        visibleListRect: viewport,
        enclosingClipRect: nil))

    // Tiny sliver below threshold is treated as offscreen.
    #expect(
      !GalleryTransitionPolicy.isAnchorVisibleOnScreen(
        anchorFrameInList: CGRect(x: 16, y: 796, width: 300, height: 200),
        visibleListRect: viewport,
        enclosingClipRect: nil))
  }
}
