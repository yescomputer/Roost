import RoostDomain
import RoostIdentity
import SwiftUI

extension LoadedPostMedia {
  var title: LocalizedStringKey {
    switch self {
    case .all: "All posts"
    case .photos: "Photos"
    case .videos: "Videos"
    case .links: "Links"
    }
  }
  var systemImage: String {
    switch self {
    case .all: "square.stack"
    case .photos: "photo"
    case .videos: "play.rectangle"
    case .links: "link"
    }
  }
  /// What the list shows while this kind is chosen, for the status bar above it.
  var shownMessage: Text {
    switch self {
    case .all: Text(verbatim: "")
    case .photos: Text("Showing posts with photos.")
    case .videos: Text("Showing posts with videos or GIFs.")
    case .links: Text("Showing posts with links.")
    }
  }
}

/// The toolbar menu that picks one kind of attachment for a bookmarks or liked-posts list.
struct LoadedPostFilterMenu: View {
  @Binding var media: LoadedPostMedia

  var body: some View {
    ReadingMenu {
      Picker(selection: $media) {
        ForEach(LoadedPostMedia.allCases, id: \.self) { kind in
          Label(kind.title, systemImage: kind.systemImage).tag(kind)
        }
      } label: {
        Text("Show")
      }
      .pickerStyle(.inline)
    } label: {
      Label(
        "Filter posts",
        systemImage: media == .all
          ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
    }
    .secondaryToolbarTool()
    .accessibilityIdentifier("loaded-post-media-filter")
  }
}

/// The status bar over a list filtered to one kind of attachment, with the way back to all.
struct LoadedPostMediaStatusBar: View {
  let media: LoadedPostMedia
  let showAll: () -> Void

  var body: some View {
    if media != .all {
      PageStatusBar(systemImage: "line.3.horizontal.decrease.circle", media.shownMessage) {
        PageStatusBarButton("Show all", identifier: "loaded-post-media-show-all", action: showAll)
      }
      .accessibilityIdentifier("loaded-post-media-status")
    }
  }
}

nonisolated struct LoadedPostFilterStatusPayload: Equatable {
  let phase: LoadedPostFilterScan.Phase
  let hasOlderPage: Bool
  /// Nothing matches so far: the status takes the place of the list.
  let empty: Bool
  let disabled: Bool

  /// What the list says about reading further back.
  nonisolated enum Display: Equatable {
    case canContinue, scanning, finished
    case failed(TimelineFailure)
  }
  var display: Display {
    switch phase {
    case .scanning: .scanning
    case .failed(let failure): .failed(failure)
    case .finished: .finished
    case .idle, .paused: hasOlderPage ? .canContinue : .finished
    }
  }
}

/// Where a filtered bookmarks or liked-posts list stands: whether older posts can still be
/// looked through, are being read, could not be read, or have all been read.
struct LoadedPostFilterStatusView: View {
  let payload: LoadedPostFilterStatusPayload
  let resume: () -> Void

  var body: some View {
    Group {
      if payload.empty {
        whole
      } else {
        footer
      }
    }
    .accessibilityIdentifier("loaded-post-filter-status")
  }

  @ViewBuilder private var whole: some View {
    switch payload.display {
    case .scanning:
      PageState(loading: Text("Looking for older posts…"))
    case .failed(let failure):
      PageState(
        failure: Text("Unable to load older posts"),
        description: Text(TimelineFailureLabel.key(failure)),
        retry: RetryAction(
          disabled: payload.disabled, identifier: "loaded-post-filter-retry", perform: resume))
    case .finished:
      PageState(
        empty: Text("No matching posts"), systemImage: "magnifyingglass",
        description: Text("All posts in this list have been read. Try other words or filters."))
    case .canContinue:
      // The page's one way forward, so it is the empty state's own action.
      ContentUnavailableView {
        Label("No matches in loaded posts", systemImage: "magnifyingglass")
      } description: {
        Text("Older posts in this list may still match.")
      } actions: {
        Button("Look for older posts", action: resume)
          .emptyStateAction()
          .disabled(payload.disabled)
          .accessibilityIdentifier("loaded-post-filter-continue")
      }
    }
  }

  @ViewBuilder private var footer: some View {
    switch payload.display {
    case .scanning:
      InlineState(loading: Text("Looking for older posts…"))
    case .failed:
      InlineState(
        failure: Text("Unable to load older posts."),
        retry: RetryAction(
          disabled: payload.disabled, identifier: "loaded-post-filter-retry", perform: resume))
    case .finished:
      InlineState(empty: Text("All posts in this list have been read."))
    case .canContinue:
      Button("Look for older posts", action: resume).quietCapsuleAction()
        .frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap)
        .disabled(payload.disabled)
        .accessibilityIdentifier("loaded-post-filter-continue")
    }
  }
}

extension TimelinePageView {
  /// The filtered bookmarks or liked posts' status in place of the list's own next-page control.
  func loadedFilterStatus(isLocalSearch: Bool, empty: Bool) -> LoadedPostFilterStatusPayload? {
    guard isLocalSearch, query.child == nil,
      query.timeline == .bookmarks || query.timeline == .likes
    else { return nil }
    return LoadedPostFilterStatusPayload(
      phase: model.filterScan.phase, hasOlderPage: model.olderPageCursor != nil, empty: empty,
      disabled: model.cooldown.waiting)
  }
}
