import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostTestSupport
import Synchronization

@testable import RoostUI

/// The cookie lease a successful page read carries for `ticket`.
func pageLease(_ ticket: TimelineLoadTicket) -> RequestLease {
  RequestLease(
    credential: CredentialRef(
      account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
    queryGeneration: ticket.generation)
}

/// Commits one read for `ticket`, as a successful page read under `pageLease` does.
func commitPage(
  _ store: TimelineStore, ticket: TimelineLoadTicket, entities: EntityDelta = EntityDelta(),
  instructions: [TimelineInstruction], cursors: [CursorPosition: FieldInput<TimelineCursor>] = [:],
  now: Date = Date()
) async throws {
  try await store.commit(
    NormalizedBatch(
      entities: entities,
      patch: TimelinePatch(
        query: ticket.binding.query, direction: ticket.direction, instructions: instructions,
        cursors: cursors),
      issues: []),
    ticket: ticket, lease: pageLease(ticket), now: now)
}

/// Replaces the page with `batch` in one refresh.
func refreshPage(_ store: TimelineStore, binding: TimelineBinding, batch: NormalizedBatch)
  async throws
{
  let ticket = try await store.begin(.refresh, binding: binding)
  try await store.commit(batch, ticket: ticket, lease: pageLease(ticket))
}

/// Binds `account`'s `timeline` and fills it with one refresh of `batch`.
func refreshedPage(
  _ store: TimelineStore, account: AccountRef, timeline: TimelineKind,
  batch: (TimelineBinding) -> NormalizedBatch
) async throws -> TimelineBinding {
  let binding = try await store.bind(
    slotID: UUID(), query: QueryIdentity(account: account.id, timeline: timeline),
    account: account)
  try await refreshPage(store, binding: binding, batch: batch(binding))
  return binding
}

/// The snapshot of a newly bound, still empty page.
func emptySnapshot(
  _ timeline: TimelineKind, owner: String? = nil, account: AccountRef, sort: String = "latest"
) async throws -> TimelineSnapshot {
  let store = TimelineStore()
  let query = QueryIdentity(account: account.id, timeline: timeline, owner: owner, sort: sort)
  let binding = try await store.bind(slotID: UUID(), query: query, account: account)
  return try await store.snapshot(binding)
}

/// A presentation input for `rows`. With `after`, it continues from that installed
/// presentation: its rows, local rows and row versions, and with `loadedCount` its count.
func presentationInput(
  _ snapshot: TimelineSnapshot, rows: [TimelineEntryRow], previous: [TimelineEntryRow] = [],
  options: ReadingProjectionOptions = .init(), text: String = "",
  feedKeywords: KeywordMatcher = .empty, after earlier: TimelinePresentation? = nil,
  loadedCount: Bool = false
) -> TimelinePresentationInput {
  var input = TimelinePresentationInput(
    snapshot: snapshot, rawRows: rows, previousRows: earlier?.rows ?? previous,
    previousLocalRows: earlier?.localSearchRows ?? [], previousState: snapshot.state,
    newPostEntries: [], noticeDismissed: false, options: options, searchText: text,
    feedKeywords: feedKeywords)
  if let earlier {
    input.previousRowVersions = earlier.rowVersions
    input.previousLocalRowVersions = earlier.localRowVersions
    if loadedCount { input.previousLoadedPostCount = earlier.loadedPostCount }
  }
  return input
}

/// A one-post entry row.
func makeRow(
  entry: String, query: QueryIdentity, post: PostRowModel,
  occurrences: [OccurrenceIdentity] = [], purpose: TimelineModulePurpose? = nil,
  preservesContext: Bool = false
) -> TimelineEntryRow {
  TimelineEntryRow(
    id: EntryIdentity(query: query, entryID: entry), pinned: false,
    children: [TimelineChildRow(id: entry, content: .post(post))], occurrences: occurrences,
    purpose: purpose, preservesContext: preservesContext)
}

/// A page model's `prepare`: counts the calls and, while paused, holds each finished
/// presentation until the test resumes it.
actor PresentationProbe {
  struct Held: Sendable {
    let id: UUID
    let input: TimelinePresentationInput
    let presentation: TimelinePresentation
  }
  private let calls = Mutex(0)
  private let holding = Mutex(false)
  private let starts = AsyncStream<Held>.makeStream(bufferingPolicy: .bufferingNewest(10))
  private var pending: [UUID: CheckedContinuation<Void, Never>] = [:]

  /// Calls so far, read without waiting for the probe.
  nonisolated var count: Int { calls.withLock { $0 } }
  func callCount() -> Int { count }
  func started() -> AsyncStream<Held> { starts.stream }
  func pause() { holding.withLock { $0 = true } }
  func pass() { holding.withLock { $0 = false } }
  func resume(_ id: UUID) { pending.removeValue(forKey: id)?.resume() }
  func resume(_ held: Held) { resume(held.id) }

  nonisolated func prepare(_ input: TimelinePresentationInput) async throws
    -> TimelinePresentation
  {
    calls.withLock { $0 += 1 }
    let value = try await TimelinePresentation.prepare(input)
    if holding.withLock({ $0 }) {
      await hold(Held(id: UUID(), input: input, presentation: value))
    }
    return value
  }

  private func hold(_ held: Held) async {
    guard holding.withLock({ $0 }) else { return }
    await withCheckedContinuation {
      pending[held.id] = $0
      starts.continuation.yield(held)
    }
  }
}

/// A post write that waits for the test's answer: an outcome, or `nil` for a server failure.
actor ControlledPostWrite: PostMutationPerforming, PostDeleting {
  private var pending: CheckedContinuation<MutationOutcome, any Error>?
  private(set) var calls = 0
  nonisolated let entered = TestEvents<Void>()
  var waiting: Bool { pending != nil }

  func perform(_ action: PostAction, desired: Bool, post: PostIdentity, owner: AccountRef)
    async throws -> MutationOutcome
  {
    try await held()
  }
  func delete(_ post: PostIdentity, owner: AccountRef) async throws {
    _ = try await held()
  }
  func answer(_ outcome: MutationOutcome?) {
    if let outcome {
      pending?.resume(returning: outcome)
    } else {
      pending?.resume(throwing: URLError(.badServerResponse))
    }
    pending = nil
  }

  private func held() async throws -> MutationOutcome {
    calls += 1
    return try await withCheckedThrowingContinuation {
      pending = $0
      entered.send(())
    }
  }
}

/// Saves a second account's home page beside the owner's saved pages: a confirmation for the
/// owner must leave it unchanged.
func saveOtherAccountHome(
  _ store: TimelineStore, cache: TimelineFileCache,
  page: (TimelineStore, AccountRef) async throws -> TimelineBinding
) async throws -> (account: AccountRef, home: TimelineBinding, archive: TimelineArchive) {
  let other = AccountRef(id: AccountID(userID: "synthetic-second"), sessionGeneration: 1)
  let otherHome = try await page(store, other)
  let otherArchive = try await store.archive(otherHome)
  try await cache.write(
    otherArchive, ticket: cache.prepareWrite(query: otherHome.query, owner: other))
  return (other, otherHome, otherArchive)
}
