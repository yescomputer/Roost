import Foundation
import Observation
import RoostDomain
import RoostIdentity

/// A list whose loaded posts a filter runs over and which can read its next older page with its
/// own cursor. The page joins the list itself; the filter then runs over it as over the rest.
@MainActor protocol LoadedPostFilterSource: AnyObject {
  var filterIsActive: Bool { get }
  /// Matches in the installed, filtered list.
  var filterMatchCount: Int { get }
  /// The cursor the next older page is read with; nil when X gave none or the list has ended.
  var olderPageCursor: String? { get }
  /// Reads the next older page and returns once the filtered list includes it.
  func loadOlderPage() async -> LoadedPostFilterScan.PageResult
}

/// Reads older pages of a bookmarks or liked-posts list while its filter finds nothing new, in
/// rounds. A round ends as soon as the matches grow. After three pages in a row without a new
/// match it pauses until the reader asks to continue; the three counts one round, not the whole
/// list. A missing cursor, or one a page hands back unchanged, ends the list rather than read
/// the same page again. A new filter, account or page supersedes the round: its late page still
/// joins the list, but its result is not used.
@MainActor @Observable final class LoadedPostFilterScan {
  nonisolated enum Phase: Sendable, Equatable {
    /// No round runs; the list may have more pages to read.
    case idle
    case scanning
    /// A round read its pages without a new match; older pages remain.
    case paused
    /// The list has no older page.
    case finished
    /// The last page could not be read. Matches already found stay.
    case failed(TimelineFailure)
  }

  nonisolated enum PageResult: Sendable, Equatable {
    case loaded
    case failed(TimelineFailure)
    /// The read gave way to something else, such as a refresh or a replaced page.
    case stopped
  }

  nonisolated static let pagesWithoutNewMatches = 3
  /// Typing settles before the first automatic page is read.
  nonisolated static let settleDelay = Duration.milliseconds(600)

  private(set) var phase = Phase.idle
  @ObservationIgnored private var generation: UInt64 = 0
  @ObservationIgnored private(set) var round: Task<Void, Never>?

  /// Ends any round. Called when the filter, the account or the page changes.
  func reset() {
    generation &+= 1
    round?.cancel()
    round = nil
    if phase != .idle { phase = .idle }
  }

  /// Starts a round for a filter that matches nothing among the loaded posts, once the filter
  /// has stayed the same for `delay`. A list without a filter, or with matches, reads nothing.
  func startIfNothingMatches(_ source: some LoadedPostFilterSource, after delay: Duration) {
    reset()
    guard source.filterIsActive else { return }
    let generation = self.generation
    round = Task { [weak self, weak source] in
      if delay > .zero {
        try? await Task.sleep(for: delay)
      }
      guard let self, let source, self.generation == generation, !Task.isCancelled,
        source.filterIsActive, source.filterMatchCount == 0
      else { return }
      await self.run(source, generation: generation)
    }
  }

  /// The reader asked to look further: after a pause, a failure, or below the matches so far.
  func resume(_ source: some LoadedPostFilterSource) {
    reset()
    guard source.filterIsActive else { return }
    let generation = self.generation
    round = Task { [weak self, weak source] in
      guard let self, let source else { return }
      await self.run(source, generation: generation)
    }
  }

  private func run(_ source: some LoadedPostFilterSource, generation: UInt64) async {
    guard var cursor = source.olderPageCursor else {
      phase = .finished
      return
    }
    phase = .scanning
    let matchesBefore = source.filterMatchCount
    var pagesWithoutMatch = 0
    while true {
      let result = await source.loadOlderPage()
      guard self.generation == generation, !Task.isCancelled else { return }
      switch result {
      case .failed(let failure):
        phase = .failed(failure)
        return
      case .stopped:
        phase = .idle
        return
      case .loaded:
        break
      }
      let next = source.olderPageCursor
      if source.filterMatchCount > matchesBefore {
        phase = next == nil || next == cursor ? .finished : .idle
        return
      }
      guard let next, next != cursor else {
        phase = .finished
        return
      }
      pagesWithoutMatch += 1
      if pagesWithoutMatch >= Self.pagesWithoutNewMatches {
        phase = .paused
        return
      }
      cursor = next
    }
  }
}

extension TimelinePageModel: LoadedPostFilterSource {
  var filterIsActive: Bool {
    guard let input, input.timeline == .bookmarks || input.timeline == .likes else { return false }
    return isSearchingLoadedPosts
  }
  var filterMatchCount: Int { matchingLocalPostCount }
  var olderPageCursor: String? {
    guard TimelineContinuation.hasMore(in: state) else { return nil }
    return state?.cursors[.bottom]?.token
  }

  /// Keywords and an attachment kind over the loaded posts. Changing them checks every loaded
  /// post again and ends a round under way; when nothing matches and the list has older pages,
  /// a new round starts once the filter settles.
  @discardableResult
  func filterLoadedPosts(
    _ filter: LoadedPostFilter, settle: Duration = LoadedPostFilterScan.settleDelay
  ) -> Task<Void, Never>? {
    guard let input, LoadedPostSearch.supports(input.timeline),
      localSearchText != filter.text || localSearchMedia != filter.media
    else { return nil }
    localSearchText = filter.text
    localSearchMedia = filter.media
    if !isSearchingLoadedPosts { localSearchRowState.clear() }
    presentationInputRevision = UUID()
    filterScan.reset()
    let presentation = prepareLocalPresentation()
    guard filterIsActive else { return presentation }
    let token = renderingID
    return Task { @MainActor [weak self] in
      await presentation?.value
      guard let self, self.renderingID == token else { return }
      self.filterScan.startIfNothingMatches(self, after: settle)
    }
  }

  /// Reads further back for the current filter, as the reader asked.
  func continueFilterScan() {
    filterScan.resume(self)
  }

  func loadOlderPage() async -> LoadedPostFilterScan.PageResult {
    let token = renderingID
    if let refresh = jobs[.refresh]?.task {
      await refresh.value
      guard token == renderingID, jobs[.refresh] == nil else { return .stopped }
    }
    guard olderPageCursor != nil else { return .stopped }
    let before = state
    if jobs[.append] == nil { load(.append) }
    guard let job = jobs[.append] else {
      return cooldown.waiting ? .failed(.localThrottle) : .stopped
    }
    await job.task.value
    guard token == renderingID else { return .stopped }
    if let failed = appendFailure, failed.job == job.id {
      return [.cancelled, .superseded].contains(failed.failure) ? .stopped : .failed(failed.failure)
    }
    // A read that succeeded commits a new state revision, which reaches the page through its
    // own snapshots; the filtered list includes the page once that state is installed.
    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
    while !Self.appendSettled(state, after: before) {
      guard token == renderingID, !Task.isCancelled, ContinuousClock.now < deadline else {
        return .stopped
      }
      try? await Task.sleep(for: .milliseconds(30))
    }
    return .loaded
  }

  static func appendSettled(_ state: TimelineState?, after before: TimelineState?)
    -> Bool
  {
    guard let state, !state.loads[.append].isLoading else { return false }
    return state.revision != before?.revision
  }
}
