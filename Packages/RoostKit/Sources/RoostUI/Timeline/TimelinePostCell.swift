import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

extension EnvironmentValues {
  /// The page is the one its tab, section or sheet shows. Reads stay active while it is.
  @Entry var timelinePageVisible = true
  /// A transient overlay covers the page: the account drawer, a sheet, an alert or the
  /// in-app browser. Exposure and playback pause under it; reads, the reading position and
  /// playback resume points stay as they are, so closing it never refreshes the page.
  @Entry var timelineOverlayPresented = false
  @Entry var openRoute: RouteOpener? = nil

  var timelineExposureEnabled: Bool { timelinePageVisible && !timelineOverlayPresented }
}
/// Opens the editor for a reply or a quote; posting itself stays unavailable.
struct ComposeOpener {
  let open: @MainActor (DraftTarget, ComposeContext) -> Void
  /// Post Video: the composer opens with the source video attached and no target post.
  var openWithVideo: (@MainActor (DraftVideoSource, ComposeContext) -> Void)? = nil
}
extension View {
  /// iPad pointer feedback for links and tappable rows; other platforms keep their default.
  func pointerHighlight(lift: Bool = false) -> some View {
    #if os(iOS)
      hoverEffect(lift ? .lift : .highlight)
    #else
      self
    #endif
  }
}
/// Pushes a route onto the navigation stack that contains the calling page.
///
/// A tab's stack is held by reference, so every body pass of the shell hands its pages an equal
/// value and nothing below re-renders for it. A closure opener is a new value each time.
nonisolated struct RouteOpener: Equatable {
  private nonisolated enum Target {
    case stack(RouteStack, zoom: ReadingZoomNavigation, tab: AppTab, account: AccountRef)
    case handler(Handler)
  }
  private nonisolated final class Handler {
    let open: @MainActor (AppRoute) -> Void
    init(_ open: @escaping @MainActor (AppRoute) -> Void) { self.open = open }
  }
  private let target: Target

  init(open: @escaping @MainActor (AppRoute) -> Void) { target = .handler(Handler(open)) }
  init(stack: RouteStack, zoom: ReadingZoomNavigation, tab: AppTab, account: AccountRef) {
    target = .stack(stack, zoom: zoom, tab: tab, account: account)
  }

  @MainActor func open(_ route: AppRoute) {
    switch target {
    case .stack(let stack, let zoom, let tab, _):
      if stack.path.last != route {
        zoom.append(route, source: nil, path: stack.path, tab: tab)
        stack.path.append(route)
      }
    case .handler(let handler): handler.open(route)
    }
  }
  /// Opens with a zoom transition from `source` where the stack supports one.
  @MainActor func open(_ route: AppRoute, zoomSource source: ReadingZoomSource?) {
    guard let source, case .stack(let stack, let zoom, let tab, let account) = target else {
      open(route)
      return
    }
    guard stack.path.last != route else { return }
    let matched = source.isValid(for: account, reduceMotion: false) ? source : nil
    zoom.append(route, source: matched, path: stack.path, tab: tab)
    stack.path.append(route)
  }

  static func == (lhs: Self, rhs: Self) -> Bool {
    switch (lhs.target, rhs.target) {
    case (
      .stack(let a, let aZoom, let aTab, let aAccount),
      .stack(let b, let bZoom, let bTab, let bAccount)
    ):
      a === b && aZoom === bZoom && aTab == bTab && aAccount == bAccount
    case (.handler(let a), .handler(let b)): a === b
    default: false
    }
  }
}
struct TimelinePostCell: View {
  let post: PostRowModel
  let occurrence: OccurrenceIdentity?
  let model: TimelinePageModel
  let renderingID: UUID
  let images: any ImageLoading
  let environment: MediaEnvironment
  let expanded: Bool
  let openMedia: (Media, GalleryZoomOrigin?, Bool) -> Void
  let zoomScope: ReadingZoomScope
  let zoomNamespace: Namespace.ID
  let entry: EntryIdentity
  let child: String
  var rowStateItem: TimelineRowStateKey.Item? = nil
  var mediaGrid = false
  var conversationConnection: TimelineConversationConnection = .none
  var section: TimelinePostSection = .full
  var pinned = false
  var focalPostID: String? = nil
  @Environment(\.postActions.timelineFeedback) private var feedback
  var body: some View {
    Group {
      if let feedback, feedback.available,
        let (position, tree) = model.feedbackContext(entry: entry, child: occurrence?.childID)
      {
        VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
          let state = feedback.state(at: position)
          if state?.current == nil {
            content(feedback: .init(position: position, tree: tree, model: feedback))
          }
          if state?.current != nil || state?.result != nil || state?.restored == false {
            TimelineFeedbackControls(position: position, model: feedback)
          }
        }.task(id: position) {
          if feedback.needsRestore(position) { await feedback.restore(position) }
        }
      } else {
        content()
      }
    }.modifier(
      PostExposureTracking(
        occurrence: section == .articleTail ? nil : occurrence, model: model,
        renderingID: renderingID))
  }
  private func galleryOrigin() -> GalleryZoomOrigin? {
    guard let postID = post.id else { return nil }
    let stateItem = rowStateItem ?? .entry(entry, child: child)
    return GalleryZoomOrigin(
      page: zoomScope.id,
      owner: post.owner,
      entry: entry,
      child: child,
      post: postID,
      rowStateKey: TimelineRowStateKey(item: stateItem, placement: .post(postID)),
      carouselMediaIDs: mediaGrid ? [] : post.media.map(\.id),
      scope: zoomScope)
  }
  private func profileMediaZoomIdentities() -> [ReadingZoomIdentity] {
    guard let postID = post.id else { return [] }
    return post.readingMedia.map { media in
      ReadingZoomIdentity(
        page: zoomScope.id, owner: post.owner, entry: entry, child: child,
        post: postID, content: .media(media.id))
    }
  }
  @ViewBuilder private func content(feedback: PostRecommendationFeedback? = nil) -> some View {
    if mediaGrid {
      ProfileMediaTile(
        post: post, images: images, environment: environment,
        zoomIdentities: profileMediaZoomIdentities(), zoomScope: zoomScope,
        open: { openMedia($0, galleryOrigin(), false) })
    } else {
      TimelinePostView(
        post: post, images: images, environment: environment, expanded: expanded,
        section: section,
        recommendationFeedback: feedback,
        openMedia: { media, revealed in
          openMedia(media, galleryOrigin(), revealed)
        }, zoomScope: zoomScope, zoomNamespace: zoomNamespace, entry: entry, child: child,
        rowStateItem: rowStateItem ?? .entry(entry, child: child),
        conversationConnection: conversationConnection, pinned: pinned, focalPostID: focalPostID
      )
    }
  }
}
/// Exposure flips for every row on a tab switch. Tracking it here, instead of in the cell,
/// keeps that change from rebuilding each post.
private struct PostExposureTracking: ViewModifier {
  let occurrence: OccurrenceIdentity?
  let model: TimelinePageModel
  let renderingID: UUID
  @State private var slot = UUID()
  @State private var isVisible = false
  @Environment(\.timelineExposureEnabled) private var exposureEnabled
  func body(content: Content) -> some View {
    content
      .modifier(
        TimelineCellVisibilityModifier(
          threshold: .half,
          onVisibilityChange: { visible in
            isVisible = visible
            if let occurrence {
              model.postVisibility(
                visible && exposureEnabled, slot: slot, occurrence: occurrence,
                renderingID: renderingID)
            }
          },
          onImmediateOffscreen: {
            isVisible = false
            if let occurrence {
              model.endPost(slot: slot, occurrence: occurrence, renderingID: renderingID)
            }
          })
      )
      .onChange(of: occurrence) { old, new in
        if let old { model.endPost(slot: slot, occurrence: old, renderingID: renderingID) }
        if let new { updateExposure(new) }
      }
      .onChange(of: renderingID) { if let occurrence { updateExposure(occurrence) } }
      .onChange(of: exposureEnabled) { if let occurrence { updateExposure(occurrence) } }
      .onDisappear {
        if let occurrence {
          model.endPost(slot: slot, occurrence: occurrence, renderingID: renderingID)
        }
      }
  }
  private func updateExposure(_ occurrence: OccurrenceIdentity) {
    model.postVisibility(
      isVisible && exposureEnabled, slot: slot, occurrence: occurrence, renderingID: renderingID)
  }
}
