import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity

/// Launches page-local opening, cache restoration, and initial projection outside `MainActor`
/// isolation so busy SwiftUI layout passes do not stall local I/O or replay.
nonisolated enum TimelinePageStartup {
  struct InitialContext: Sendable {
    let filters: FilterRuleSet
    let filterRevision: UInt64
    let feedKeywords: KeywordMatcher
    let replyKeywords: KeywordMatcher
    let hardLabor: HardLaborHandleMatcher
    let options: ReadingProjectionOptions
    let includeExposure: Bool
    let presentationInputRevision: UUID
    let presentationRevision: UUID
  }

  struct PreparedSnapshot: Sendable {
    let snapshot: TimelineSnapshot
    let rawRows: [TimelineEntryRow]
    let presentation: TimelinePresentation
    let context: InitialContext
  }

  @discardableResult
  static func launchClose(
    previous: Task<Void, Never>?,
    reader: TimelineReader,
    binding: TimelineBinding,
    anchor: ViewportAnchor?,
    observation: UInt64?
  ) -> Task<Void, Never> {
    Task {
      await previous?.value
      await reader.close(binding, viewport: anchor, observation: observation)
    }
  }

  static func startOpening(
    slot: UUID,
    query: QueryIdentity,
    account: AccountRef,
    reader: TimelineReader,
    pendingClose: Task<Void, Never>?,
    token: UUID,
    refresh: Bool,
    initial: InitialContext,
    snapshotScope: TimelineSnapshotScope = .full,
    projector: any TimelineProjecting,
    preparePresentation:
      @escaping @Sendable (TimelinePresentationInput) async throws -> TimelinePresentation,
    model: TimelinePageModel
  ) -> Task<Void, Never> {
    Task { [weak model] in
      var opened: TimelineBinding?
      do {
        try Task.checkCancellation()
        if let pendingClose {
          await pendingClose.value
          try Task.checkCancellation()
        }
        let binding = try await reader.open(slotID: slot, query: query, account: account)
        opened = binding
        try Task.checkCancellation()
        let cache = try await reader.restore(binding)
        try Task.checkCancellation()
        let snapshots = try await reader.snapshots(binding, scope: snapshotScope)
        try Task.checkCancellation()

        let firstSnapshot = await nextSnapshot(from: snapshots)
        try Task.checkCancellation()

        let prepared = try await prepareInitialSnapshot(
          firstSnapshot, initial: initial, projector: projector,
          preparePresentation: preparePresentation)
        try Task.checkCancellation()

        let installed: Bool
        if let target = model {
          installed = await target.finishOpening(
            binding: binding, cache: cache, snapshots: snapshots,
            firstSnapshot: firstSnapshot, prepared: prepared, token: token, refresh: refresh)
        } else {
          installed = false
        }
        if !installed {
          await reader.discard(binding)
        }
      } catch {
        if let opened {
          await reader.discard(opened)
        }
        if !Task.isCancelled, let target = model {
          await target.failedOpening(token)
        }
      }
    }
  }

  private static func nextSnapshot(
    from snapshots: AsyncStream<TimelineSnapshot>
  ) async -> TimelineSnapshot? {
    var iterator = snapshots.makeAsyncIterator()
    return await iterator.next()
  }

  @concurrent
  private static func prepareInitialSnapshot(
    _ snapshot: TimelineSnapshot?,
    initial: InitialContext,
    projector: any TimelineProjecting,
    preparePresentation:
      @Sendable (TimelinePresentationInput) async throws -> TimelinePresentation
  ) async throws -> PreparedSnapshot? {
    guard let snapshot, !snapshot.state.entries.isEmpty else { return nil }
    do {
      let rawRows = try await projector.project(snapshot, filters: initial.filters)
      try Task.checkCancellation()
      let input = TimelinePresentationInput(
        snapshot: snapshot, rawRows: rawRows, previousRows: [], previousLocalRows: [],
        previousState: nil, newPostEntries: [], noticeDismissed: false,
        options: initial.options, searchText: "",
        feedKeywords: initial.feedKeywords, replyKeywords: initial.replyKeywords,
        hardLabor: initial.hardLabor, previousRowVersions: [:],
        previousLocalRowVersions: [:], includeExposure: initial.includeExposure)
      let presentation = try await preparePresentation(input)
      try Task.checkCancellation()
      return PreparedSnapshot(
        snapshot: snapshot, rawRows: rawRows, presentation: presentation, context: initial)
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      return nil
    }
  }
}
