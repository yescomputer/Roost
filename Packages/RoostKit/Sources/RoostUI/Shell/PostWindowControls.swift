import RoostDomain
import RoostIdentity
import RoostPlatform
import SwiftUI

/// Opens a post in a window of its own. Like `RouteOpener`, it forwards to a handler that keeps
/// its identity across body passes, so pages reading it are not redrawn for a new closure.
nonisolated struct PostWindowOpener: Equatable {
  @MainActor final class Handler {
    var open: @MainActor (PostIdentity, AccountRef) -> Void = { _, _ in }
  }
  private let handler: Handler
  init(handler: Handler) { self.handler = handler }
  @MainActor func open(_ post: PostIdentity, _ owner: AccountRef) { handler.open(post, owner) }
  static func == (lhs: Self, rhs: Self) -> Bool { lhs.handler === rhs.handler }
}

struct PostWindowLauncher: ViewModifier {
  let service: AccountService
  @Environment(\.supportsMultipleWindows) private var supported
  @Environment(\.openWindow) private var openWindow
  @State private var handler = PostWindowOpener.Handler()
  func body(content: Content) -> some View {
    content.transformEnvironment(\.postActions) { $0.postWindowOpener = opener }
  }
  private var opener: PostWindowOpener? {
    guard supported else { return nil }
    handler.open = { [service, openWindow] post, owner in
      guard let snapshot = service.current, snapshot.isAccountVisible(owner.id),
        let account = snapshot.accounts.first(where: {
          $0.reference == owner && $0.status != .signingOut
        }), let route = PostWindowRoute(registration: account.registration, post: post)
      else { return }
      openWindow(id: PostWindowRoute.windowID, value: route)
    }
    return PostWindowOpener(handler: handler)
  }
}

struct PostWindowButton: View {
  let post: PostIdentity
  let owner: AccountRef
  @Environment(\.postActions.postWindowOpener) private var opener
  var body: some View {
    if let opener {
      Button {
        opener.open(post, owner)
      } label: {
        Label("Open in New Window", systemImage: "rectangle.on.rectangle")
          .labelStyle(.iconOnly)
          .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
      }.accessibilityIdentifier("open-post-window")
    }
  }
}
