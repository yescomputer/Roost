public import Foundation
public import Observation
import RoostDomain
public import RoostIdentity

public enum BookmarkSearchSource: Sendable, Equatable {
  case library, server, localFallback, localAfterEmpty
}

/// A server result and a local filter retain different pages, cursors and cache identities.
@MainActor @Observable public final class BookmarkSearchModel {
  public let owner: AccountRef
  public private(set) var source = BookmarkSearchSource.library
  public private(set) var submitted = ""
  public private(set) var generation = UUID()
  public let library = TimelinePageModel()
  let cooldown = LocalRequestCooldown()
  public private(set) var server = TimelinePageModel()
  public var serverQuery: QueryIdentity? {
    guard !submitted.isEmpty else { return nil }
    return QueryIdentity(
      account: owner.id, timeline: .bookmarks, child: "search", filter: submitted)
  }
  public init(owner: AccountRef) { self.owner = owner }
  public func stop() {
    generation = UUID()
    cooldown.reset()
    library.stop()
    server.stop()
    server = TimelinePageModel()
    submitted = ""
    source = .library
  }
  public func submit(_ text: String, owner: AccountRef) {
    guard self.owner == owner else { return }
    let next = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard next.isEmpty || !cooldown.waiting else { return }
    generation = UUID()
    server.stop()
    server = TimelinePageModel()
    submitted = next
    library.useLoadedContentOnly(!next.isEmpty)
    library.searchLoadedPosts("")
    source = submitted.isEmpty ? .library : .server
  }
  public func serverChanged(generation: UUID, owner: AccountRef) {
    guard self.generation == generation, self.owner == owner, source == .server,
      let query = serverQuery, server.owns(query: query, account: owner)
    else { return }
    cooldown.adopt(server.cooldown)
    let failures =
      server.state?.loads.values.compactMap { value -> TimelineFailure? in
        if case .failed(let failure) = value { failure } else { nil }
      } ?? []
    let recoverable: Set<TimelineFailure> = [.transport, .offline, .decoding, .unavailable]
    if failures.contains(where: { !recoverable.contains($0) }) { return }
    let actionable = !failures.isEmpty
    // Cancellation leaves the selected source intact.
    if server.phase == .failed || actionable {
      source = .localFallback
      library.useLoadedContentOnly(true)
      library.searchLoadedPosts(submitted)
      return
    }
    guard isConfirmedEmptyServerResult(),
      LoadedPostSearch.hasMatch(in: library.localSearchRows, text: submitted)
    else { return }
    source = .localAfterEmpty
    library.useLoadedContentOnly(true)
    library.searchLoadedPosts(submitted)
  }

  private func isConfirmedEmptyServerResult() -> Bool {
    guard server.phase == .ready,
      !server.hasActiveLoad,
      !server.awaitingRefresh,
      let state = server.state,
      state.lastRefresh != nil,
      state.earlierWindow == nil,
      state.laterWindow == nil,
      server.rows.isEmpty,
      !server.containsPost,
      !TimelineContinuation.hasMore(in: state)
    else { return false }
    return !state.entries.contains { entry in
      switch entry.content {
      case .item(let item): Self.isContentItem(item)
      case .module(let items): items.contains { Self.isContentItem($0.content) }
      }
    }
  }

  private nonisolated static func isContentItem(_ item: TimelineItemContent) -> Bool {
    switch item {
    case .cursor(.top, _), .cursor(.bottom, _): false
    case .label(let text): !text.isEmpty
    default: true
    }
  }
}
