import Foundation
import RoostDomain
import RoostIdentity
import SwiftUI

/// Keep the complete, filtered page in the model and cache. Only the collection folds it.
/// Each control borrows an entry ID from its range, but has no post or exposure occurrence.
nonisolated struct HomeFeedUpdates {
  static let revealLimit = 2
  static let foldThreshold = 20
  static let batchSize = 10

  private(set) var pending: Set<EntryIdentity> = []
  private(set) var buffered = false
  private(set) var version = UUID()
  private(set) var revealRevision: UInt64?

  mutating func reconcile(
    query: QueryIdentity, rows: [TimelineEntryRow], unread: Set<EntryIdentity>,
    previous: TimelineState?, state: TimelineState
  ) {
    guard query.timeline == .home else { return }
    let refresh = state.lastRefresh
    if refresh?.showLatest == true || state.lastRead?.windowNavigation == true {
      if !pending.isEmpty || revealRevision != nil { self = Self() }
      return
    }
    let wasPending = pending
    if !pending.isEmpty { pending.formIntersection(rows.map(\.id)) }
    if refresh?.startedAt != previous?.lastRefresh?.startedAt {
      revealRevision = nil
      // Never fold posts again after an expansion, even on a subsequent refresh.
      let existing = Set(previous?.entries.map(\.id) ?? [])
      let prefix = rows.prefix {
        unread.contains($0.id) && !existing.contains($0.id) && !$0.pinned && $0.windowGaps.isEmpty
      }
      if query.sort == "ranked" {
        buffered = true
        pending.formUnion(prefix.map(\.id))
      } else if query.sort == "latest" {
        if prefix.count > Self.foldThreshold {
          // Leave a reading stretch on both sides so approaching the group from
          // either direction shows the surrounding conversation first.
          pending.formUnion(prefix.dropFirst(8).dropLast(8).map(\.id))
        } else if (1...Self.revealLimit).contains(prefix.count), pending.isEmpty {
          revealRevision = state.revision
        }
      }
    }
    // A buffer requires an existing page to read. Never hide the only remaining posts.
    if buffered, !pending.isEmpty, rows.allSatisfy({ pending.contains($0.id) }) {
      pending.removeAll()
    }
    if pending != wasPending || !pending.isEmpty { version = UUID() }
  }

  mutating func reveal(_ entries: Set<EntryIdentity>) {
    pending.subtract(entries)
    version = UUID()
  }

  func project(_ rows: [TimelineEntryRow]) -> [TimelineEntryRow] {
    guard !pending.isEmpty else { return rows }
    // Ranked updates have a single reveal action in the floating notice. Inserting
    // even a one-line placeholder here would push the current first post down.
    if buffered { return rows.filter { !pending.contains($0.id) } }
    var result: [TimelineEntryRow] = []
    var index = 0
    while index < rows.count {
      let row = rows[index]
      guard pending.contains(row.id) else {
        result.append(row)
        index += 1
        continue
      }
      let start = index
      while index < rows.count && pending.contains(rows[index].id)
        && index - start < 3 * Self.batchSize
      { index += 1 }
      var control = TimelineEntryRow(id: row.id, pinned: false, children: [], occurrences: [])
      control.foldedEntries = rows[start..<index].map(\.id)
      result.append(control)
    }
    return result
  }
}

struct FoldedUpdatesView: View {
  let entries: [EntryIdentity]
  let model: TimelinePageModel
  let renderingID: UUID
  @Environment(\.readingServices.preferences) private var preferences

  var body: some View {
    VStack(spacing: 4) {
      if entries.count <= HomeFeedUpdates.batchSize {
        Button {
          expand(entries[...])
        } label: {
          Label("Show \(entries.count) new posts", systemImage: "rectangle.stack")
            .frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap)
        }
      } else {
        Text("\(entries.count) posts folded").font(.subheadline).foregroundStyle(.secondary)
        ViewThatFits(in: .horizontal) {
          HStack { controls }
          VStack { controls }
        }
      }
    }
    .buttonStyle(.borderless)
    .frame(maxWidth: .infinity)
    .accessibilityIdentifier("timeline-folded-updates")
  }

  @ViewBuilder private var controls: some View {
    Button {
      expand(entries.prefix(HomeFeedUpdates.batchSize))
    } label: {
      Label("Newer first", systemImage: "arrow.down").minimumTapTarget()
    }
    Button {
      expand(entries.suffix(HomeFeedUpdates.batchSize))
    } label: {
      Label("Older first", systemImage: "arrow.up").minimumTapTarget()
    }
  }

  private func expand(_ selected: ArraySlice<EntryIdentity>) {
    guard model.renderingID == renderingID else { return }
    ReadingHaptic.selection.play(preferences)
    model.revealUpdates(Set(selected))
  }
}

extension TimelinePageModel {
  func revealUpdates(_ entries: Set<EntryIdentity>) {
    guard !feedUpdates.pending.isDisjoint(with: entries) else { return }
    feedUpdates.reveal(entries)
    presentationRevision = UUID()
    updateNewPostNotice()
  }

  /// Read one nearby server gap from either side after scrolling settles. Do not walk
  /// cursors in a loop. A failed gap stays actionable via its usual directional retry.
  func scheduleGapPrefetch() {
    gapPrefetch?.cancel()
    guard let candidate = nearbyGap() else { return }
    let token = renderingID
    gapPrefetch = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
      guard let self, self.renderingID == token, let next = self.nearbyGap(),
        next == candidate
      else { return }
      self.load(.middle(next.id), reason: .automatic)
      if self.jobs[.middle(next.id)] != nil { self.prefetchedGaps[next.id] = next.cursor }
    }
  }

  func nearbyGap() -> (id: String, cursor: TimelineCursor)? {
    guard sceneActive, automaticRefreshEnabled, !automaticRefreshBlocked,
      !cooldown.waiting, input?.timeline == .home, input?.sort == "latest",
      path.isSatisfied, jobs.isEmpty, let state, !state.cursors.isEmpty
    else { return nil }
    for entry in visible {
      guard let index = rowIndices[entry] else { continue }
      for row in displayedRows[max(0, index - 3)..<min(displayedRows.count, index + 4)] {
        guard row.children.count == 1, case .gap(.middle(let id)) = row.children[0].content,
          let cursor = state.cursors[.gap(id)], prefetchedGaps[id] != cursor,
          (state.loads[.middle(id)] ?? .idle) == .idle
        else { continue }
        return (id, cursor)
      }
    }
    return nil
  }
}
