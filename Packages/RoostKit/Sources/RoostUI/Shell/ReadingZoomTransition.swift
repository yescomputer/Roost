import Foundation
import Observation
import RoostDomain
import RoostIdentity
import SwiftUI

/// One rendered placement, rather than a post shared by several timeline entries.
struct ReadingZoomIdentity: Hashable {
  enum Content: Hashable {
    case media(MediaIdentity)
    case quote(PostIdentity)
  }
  let page: UUID
  let owner: AccountRef
  let entry: EntryIdentity
  let child: String
  let post: PostIdentity
  let content: Content
}

/// The page owns this lifetime. Transition metadata keeps only a weak reference, so a
/// discarded page cannot provide a source to a later destination with the same remote ID.
@MainActor @Observable final class ReadingZoomScope {
  let id = UUID()
  let owner: AccountRef
  private(set) var valid = true
  init(owner: AccountRef) { self.owner = owner }
  func invalidate() { valid = false }
  func matches(_ identity: ReadingZoomIdentity, owner: AccountRef, reduceMotion: Bool) -> Bool {
    !reduceMotion && valid && self.owner == owner && identity.owner == owner && id == identity.page
  }
}

struct ReadingZoomSource {
  let identity: ReadingZoomIdentity
  let namespace: Namespace.ID
  weak var scope: ReadingZoomScope?

  @MainActor func isValid(for owner: AccountRef, reduceMotion: Bool) -> Bool {
    scope?.matches(identity, owner: owner, reduceMotion: reduceMotion) == true
  }
}

/// Ephemeral metadata parallels the existing controlled AppRoute path; it is never persisted.
@MainActor @Observable final class ReadingZoomNavigation {
  struct Entry {
    let id: UUID
    let route: AppRoute
    let source: ReadingZoomSource?
  }
  private var stacks: [AppTab: [Entry]] = [:]

  func reconcile(_ path: [AppRoute], tab: AppTab) {
    let existing = stacks[tab] ?? []
    guard existing.map(\.route) != path else { return }
    let common = zip(existing, path).prefix { pair in pair.0.route == pair.1 }.count
    stacks[tab] =
      Array(existing.prefix(common))
      + path.dropFirst(common).map {
        Entry(id: UUID(), route: $0, source: nil)
      }
  }

  func append(_ route: AppRoute, source: ReadingZoomSource?, path: [AppRoute], tab: AppTab) {
    reconcile(path, tab: tab)
    stacks[tab, default: []].append(Entry(id: UUID(), route: route, source: source))
  }

  /// A destination latches this token once on creation. Older destinations for the same
  /// AppRoute retain their token when another occurrence is pushed farther into the stack.
  func destinationToken(for route: AppRoute, path: [AppRoute], tab: AppTab) -> UUID? {
    guard let entries = stacks[tab], entries.map(\.route) == path else { return nil }
    return entries.last(where: { $0.route == route })?.id
  }

  func source(for token: UUID?, route: AppRoute, tab: AppTab) -> ReadingZoomSource? {
    guard let token else { return nil }
    return stacks[tab]?.first(where: { $0.id == token && $0.route == route })?.source
  }

  func clear() { stacks = [:] }
}

struct ReadingZoomSourceModifier: ViewModifier {
  let source: ReadingZoomSource?
  let owner: AccountRef
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @ViewBuilder func body(content: Content) -> some View {
    #if os(iOS)
      if let source, source.isValid(for: owner, reduceMotion: reduceMotion) {
        content.matchedTransitionSource(id: source.identity, in: source.namespace)
      } else {
        content
      }
    #else
      content
    #endif
  }
}

extension EnvironmentValues {
  /// The destination opened without a zoom transition, so it needs its own drag to close.
  @Entry var galleryDismissesByDrag = false
}

struct ReadingZoomDestinationModifier: ViewModifier {
  let source: ReadingZoomSource?
  let owner: AccountRef
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  /// Latched on presentation so toggling Reduce Motion or retiring the source scope while a
  /// gallery or destination is open does not flip the view branch and recreate its `@State`.
  @State private var latchedZoom: Bool?
  @ViewBuilder func body(content: Content) -> some View {
    #if os(iOS)
      let currentValid = source?.isValid(for: owner, reduceMotion: reduceMotion) == true
      let useZoom = latchedZoom ?? currentValid
      Group {
        if useZoom, let source {
          content.navigationTransition(.zoom(sourceID: source.identity, in: source.namespace))
        } else {
          content.environment(\.galleryDismissesByDrag, true)
        }
      }
      .onAppear {
        if latchedZoom == nil { latchedZoom = currentValid }
      }
    #else
      content
    #endif
  }
}

/// A one-time descriptor tied to SwiftUI's destination lifetime, not changing route data.
/// Registry entries can be removed on pop without changing the disappearing destination's
/// transition. The descriptor retains no page: its source still has a weak scope and every
/// use checks the exact owner and current motion preference.
struct ReadingRouteDestination<Destination: View>: View {
  private struct Seed {
    let token: UUID?
    let source: ReadingZoomSource?
  }
  let owner: AccountRef
  let destination: Destination
  @State private var seed: Seed
  init(
    route: AppRoute, tab: AppTab, owner: AccountRef, navigation: ReadingZoomNavigation,
    path: [AppRoute], @ViewBuilder destination: () -> Destination
  ) {
    self.owner = owner
    self.destination = destination()
    let token = navigation.destinationToken(for: route, path: path, tab: tab)
    _seed = State(
      initialValue: Seed(
        token: token, source: navigation.source(for: token, route: route, tab: tab)))
  }
  var body: some View {
    destination.modifier(ReadingZoomDestinationModifier(source: seed.source, owner: owner))
  }
}
