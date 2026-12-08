public import Foundation
public import Observation
public import RoostApplication
public import RoostDomain
public import RoostIdentity
import RoostPlatform

/// One shared model for all saved-post pages in an account/session. A newer load or a write
/// invalidates every earlier load, including its error/loading state.
@MainActor @Observable public final class UnsentPostsModel {
  nonisolated struct LocalCopyResult: Equatable {
    let id = UUID()
    let saved: Bool
  }
  private(set) var localCopyResult: LocalCopyResult?
  func dismissLocalCopyResult() { localCopyResult = nil }
  public let owner: AccountRef
  public private(set) var xDrafts: [UnsentPost] = []
  public private(set) var scheduled: [UnsentPost] = []
  public private(set) var localCopies: [Draft] = []
  public private(set) var tasks: [UnsentTaskSnapshot] = []
  public private(set) var busy = false
  public private(set) var deletingIDs: Set<String> = []
  public private(set) var loaded = false
  public private(set) var loading = false
  /// The lists could not be read. A read after a write can fail on its own, for example when
  /// other pages hold the host's request capacity, so it never reports the write as failed.
  public private(set) var failed = false
  /// The latest draft or schedule action failed. Starting another action clears it.
  public private(set) var actionFailed = false
  public private(set) var last: UnsentTaskSnapshot?
  public let coordinator: UnsentCoordinator
  @ObservationIgnored private let drafts: any DraftStoring
  @ObservationIgnored private let journal: any UnsentPublicationPersisting
  @ObservationIgnored private let publisher: PublishCoordinator
  @ObservationIgnored private let quoteAddress: QuoteAddress
  @ObservationIgnored private var active = true
  @ObservationIgnored private var generation = UUID()
  public init(
    owner: AccountRef, coordinator: UnsentCoordinator, drafts: any DraftStoring,
    journal: any UnsentPublicationPersisting, publisher: PublishCoordinator,
    quoteAddress: @escaping QuoteAddress = { _, _ in nil }
  ) {
    self.owner = owner
    self.coordinator = coordinator
    self.drafts = drafts
    self.journal = journal
    self.publisher = publisher
    self.quoteAddress = quoteAddress
  }
  public func stop() {
    active = false
    generation = UUID()
    busy = false
    deletingIDs = []
    xDrafts = []
    scheduled = []
    tasks = []
    localCopies = []
    last = nil
    localCopyResult = nil
    loaded = false
    loading = false
    failed = false
    actionFailed = false
  }
  private func accepts(_ ticket: UUID) -> Bool {
    active && generation == ticket && !Task.isCancelled
  }
  private func begin(clearReadFailure: Bool = true) -> UUID? {
    guard active, !busy else { return nil }
    let ticket = UUID()
    generation = ticket
    busy = true
    loading = false
    actionFailed = false
    if clearReadFailure { failed = false }
    return ticket
  }
  private func end(_ ticket: UUID) { if active && generation == ticket { busy = false } }
  public func load(recover: Bool = false) async {
    guard active, !busy else { return }
    let ticket = UUID()
    generation = ticket
    await refresh(ticket, recover: recover)
  }
  private func refresh(
    _ ticket: UUID, recover: Bool = false, confirmed: UnsentTaskSnapshot? = nil
  ) async {
    guard accepts(ticket) else { return }
    loading = true
    // Cancellation rejects the result, but the current read still owns its loading flag.
    // A superseded ticket or a stopped model owns no page state, including this cleanup.
    defer { if active && generation == ticket { loading = false } }
    failed = false
    do {
      let recovered =
        recover
        ? try await coordinator.restore(owner: owner) : await coordinator.snapshots(owner: owner)
      guard accepts(ticket) else { return }
      tasks = recovered
      let local = try await drafts.drafts(owner: owner).drafts.filter {
        $0.unsent?.auxiliary == true
      }
      guard accepts(ticket) else { return }
      localCopies = local
      async let draftRead = coordinator.read(.draft, owner: owner)
      async let scheduledRead = coordinator.read(.scheduled, owner: owner)
      let incomingDrafts = try await draftRead
      let incomingScheduled = try await scheduledRead
      let snapshots = await coordinator.snapshots(owner: owner)
      try await drafts.validateOwner(owner)
      guard accepts(ticket) else { return }
      xDrafts = incomingDrafts.map { row in
        row.preservingKnownContent(
          from: confirmedContent(for: row, snapshot: confirmed)
            ?? xDrafts.first { $0.id == row.id })
      }
      scheduled = incomingScheduled.map { row in
        row.preservingKnownContent(
          from: confirmedContent(for: row, snapshot: confirmed)
            ?? scheduled.first { $0.id == row.id })
      }.sorted {
        ($0.executeAtSeconds ?? Int64.max, $0.id) < ($1.executeAtSeconds ?? Int64.max, $1.id)
      }
      tasks = snapshots
      loaded = true
    } catch {
      guard accepts(ticket) else { return }
      failed = true
    }
  }
  /// A completed, independently matched edit is also evidence of the user's explicit intent.
  /// Use that baseline when, for example, the user removed a disclosure. A later partial list
  /// alone still cannot erase any previously known field.
  private func confirmedContent(for row: UnsentPost, snapshot: UnsentTaskSnapshot?) -> UnsentPost? {
    guard snapshot?.outcome == .confirmed, let receipt = snapshot?.receipt,
      receipt.operation.kind == row.kind,
      (receipt.remoteID ?? receipt.operation.targetIDs.first) == row.id
    else { return nil }
    switch receipt.operation {
    case .createDraft, .editDraft, .createScheduled, .editScheduled:
      return UnsentPost(id: row.id, kind: row.kind, content: receipt.content, savedAt: row.savedAt)
    default: return nil
    }
  }
  /// A confirmed write updates the loaded lists in place, so its sheet closes without waiting
  /// on another read. Any other outcome reads X again to show what is actually there.
  private func install(_ result: UnsentTaskSnapshot, ticket: UUID) async throws
    -> UnsentTaskSnapshot?
  {
    try await drafts.validateOwner(owner)
    guard accepts(ticket) else { return nil }
    if result.outcome == .confirmed, let receipt = result.receipt, loaded {
      apply(receipt)
      let local = try await drafts.drafts(owner: owner).drafts.filter {
        $0.unsent?.auxiliary == true
      }
      let snapshots = await coordinator.snapshots(owner: owner)
      guard accepts(ticket) else { return nil }
      localCopies = local
      tasks = snapshots
    } else {
      await refresh(ticket, confirmed: result)
    }
    guard accepts(ticket) else { return nil }
    last = result
    return result
  }
  private func apply(_ receipt: UnsentPublication) {
    let operation = receipt.operation
    func change(_ rows: [UnsentPost]) -> [UnsentPost] {
      var rows = rows
      switch operation {
      case .createDraft, .createScheduled:
        guard let id = receipt.remoteID else { return rows }
        rows.removeAll { $0.id == id }
        rows.append(
          UnsentPost(
            id: id, kind: operation.kind, content: receipt.content,
            executeAtSeconds: operation.executeAtSeconds,
            state: operation.kind == .scheduled ? .scheduled : nil,
            authorID: operation.kind == .draft ? owner.id.userID : nil, savedAt: Date()))
      case .editDraft(let id), .editScheduled(let id, _):
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return rows }
        let old = rows[index]
        rows[index] = UnsentPost(
          id: id, kind: old.kind, content: receipt.content,
          executeAtSeconds: operation.executeAtSeconds ?? old.executeAtSeconds,
          state: old.state, authorID: old.authorID, savedAt: Date())
      case .deleteDrafts, .deleteScheduled, .deletePublishedDraft, .publishDraft:
        let removed = Set(operation.targetIDs)
        rows.removeAll { removed.contains($0.id) }
      }
      return rows
    }
    if operation.kind == .draft {
      xDrafts = change(xDrafts)
    } else {
      scheduled = change(scheduled).sorted {
        ($0.executeAtSeconds ?? Int64.max, $0.id) < ($1.executeAtSeconds ?? Int64.max, $1.id)
      }
    }
  }
  public func move(_ draft: Draft, at date: Date? = nil) async -> UnsentTaskSnapshot? {
    guard let ticket = begin() else { return nil }
    defer { end(ticket) }
    do {
      if draft.unsent?.locksSending == true {
        let result = try await coordinator.reconcile(draft, owner: owner)
        return try await install(result, ticket: ticket)
      }
      let seconds = try date.map { try ScheduleTime.seconds($0, now: Date()) }
      guard UnsentEligibility.local(draft, scheduled: seconds != nil) == .supported else {
        throw UnsentError.unavailable
      }
      let prepared = try await publisher.prepareForUnsent(
        draft, scheduled: seconds != nil, owner: owner)
      guard accepts(ticket) else { return nil }
      var quote: String?
      if case .quote(let post) = draft.target {
        quote = await quoteAddress(post, owner)?.absoluteString
      }
      guard accepts(ticket) else { return nil }
      if case .quote = draft.target, quote == nil { throw UnsentError.unavailable }
      let reply: String?
      if case .reply(let post) = prepared.target { reply = post.postID } else { reply = nil }
      var content = UnsentContent.text(
        prepared.text, replyTo: reply, quoteURL: quote,
        madeWithAI: prepared.options.madeWithAI, paidPartnership: prepared.options.paidPartnership)
      guard prepared.attachments.allSatisfy({ $0.upload != nil }) else {
        throw UnsentError.unavailable
      }
      content.fields["media_ids"] = .array(
        prepared.attachments.compactMap(\.upload?.mediaID).map(JSONValue.string))
      let result = try await coordinator.perform(
        prepared, operation: seconds.map(UnsentOperation.createScheduled) ?? .createDraft,
        content: content, baseline: baseline(seconds == nil ? .draft : .scheduled), owner: owner)
      return try await install(result, ticket: ticket)
    } catch {
      guard accepts(ticket) else { return nil }
      do {
        let rows = try await drafts.drafts(owner: owner)
        guard accepts(ticket) else { return nil }
        guard let latest = rows.drafts.first(where: { $0.id == draft.id }) else {
          actionFailed = true
          return nil
        }
        let result = UnsentTaskSnapshot(
          draft: latest, receipt: latest.unsent,
          outcome: .notSent(PublishFailure.classifyBeforeDispatch(error)), dispatched: false)
        last = result
        actionFailed = true
        return result
      } catch {
        guard accepts(ticket) else { return nil }
        actionFailed = true
        return nil
      }
    }
  }
  public func save(content: UnsentContent, source: UnsentPost?, at date: Date?, local: Draft? = nil)
    async -> UnsentTaskSnapshot?
  {
    if source?.matches(content: content, scheduledAt: date) == true { return nil }
    guard let ticket = begin() else { return nil }
    defer { end(ticket) }
    do {
      let seconds = try date.map { try ScheduleTime.seconds($0, now: Date()) }
      let operation: UnsentOperation
      if let seconds {
        operation = source.map { .editScheduled($0.id, seconds) } ?? .createScheduled(seconds)
      } else {
        operation = source.map { .editDraft($0.id) } ?? .createDraft
      }
      if let source, source.kind != operation.kind { throw UnsentError.unavailable }
      let draft = try await auxiliary(
        content: content, operation: operation, expected: source.map { [$0] } ?? [], existing: local
      )
      guard accepts(ticket) else { return nil }
      let result = try await coordinator.perform(
        draft, operation: operation, content: content, expected: source.map { [$0] } ?? [],
        baseline: baseline(operation.kind), auxiliary: true, owner: owner)
      return try await install(result, ticket: ticket)
    } catch {
      guard accepts(ticket) else { return nil }
      actionFailed = true
      return nil
    }
  }
  public func delete(_ selected: [UnsentPost]) async {
    guard !selected.isEmpty, let first = selected.first,
      selected.allSatisfy({ $0.kind == first.kind }),
      Set(selected.map(\.id)).count == selected.count, let ticket = begin()
    else { return }
    deletingIDs = Set(selected.map(\.id))
    defer {
      if generation == ticket { deletingIDs = [] }
      end(ticket)
    }
    do {
      let operation: UnsentOperation
      if first.kind == .draft {
        operation = .deleteDrafts(selected.map(\.id))
      } else {
        guard selected.count == 1 else { throw UnsentError.unavailable }
        operation = .deleteScheduled(first.id)
      }
      let draft = try await auxiliary(
        content: first.content, operation: operation, expected: selected)
      guard accepts(ticket) else { return }
      let result = try await coordinator.perform(
        draft, operation: operation, content: first.content, expected: selected, auxiliary: true,
        owner: owner)
      _ = try await install(result, ticket: ticket)
    } catch {
      guard accepts(ticket) else { return }
      actionFailed = true
    }
  }
  public func publish(_ source: UnsentPost, local: Draft? = nil) async -> UnsentTaskSnapshot? {
    guard let ticket = begin() else { return nil }
    defer { end(ticket) }
    do {
      let initial = try UnsentCoordinator.localDraft(for: source, owner: owner)
      let saved = try await auxiliary(
        content: source.content, operation: .publishDraft(source.id), expected: [source],
        existing: local, initial: initial)
      guard accepts(ticket) else { return nil }
      let result = try await coordinator.publish(source, draft: saved, owner: owner)
      return try await install(result, ticket: ticket)
    } catch {
      guard accepts(ticket) else { return nil }
      actionFailed = true
      return nil
    }
  }
  public func reconcile(_ snapshot: UnsentTaskSnapshot, choosing id: String? = nil) async {
    guard let ticket = begin() else { return }
    defer { end(ticket) }
    do {
      let result = try await coordinator.reconcile(snapshot.draft, owner: owner, choosing: id)
      _ = try await install(result, ticket: ticket)
    } catch {
      guard accepts(ticket) else { return }
      actionFailed = true
    }
  }
  public func acknowledge(_ snapshot: UnsentTaskSnapshot) async {
    guard let ticket = begin() else { return }
    defer { end(ticket) }
    do {
      let released = try await coordinator.acknowledgeNoCreation(
        snapshot.draft, owner: owner, checked: true)
      _ = try await install(
        UnsentTaskSnapshot(
          draft: released, receipt: released.unsent, outcome: .unlocked,
          dispatched: snapshot.dispatched), ticket: ticket)
    } catch {
      guard accepts(ticket) else { return }
      actionFailed = true
    }
  }
  public func retryCleanup(_ snapshot: UnsentTaskSnapshot) async {
    guard let ticket = begin() else { return }
    defer { end(ticket) }
    do {
      let result = try await coordinator.retryPublishedDraftCleanup(snapshot.draft, owner: owner)
      _ = try await install(result, ticket: ticket)
    } catch {
      guard accepts(ticket) else { return }
      actionFailed = true
    }
  }
  /// Removes an on-device copy of an X draft or schedule action and its files. X is unchanged.
  public func deleteLocalCopy(_ draft: Draft, attachments: any AttachmentStoring) async -> Bool {
    guard draft.unsent?.auxiliary == true, let revision = draft.revision,
      let ticket = begin(clearReadFailure: false)
    else { return false }
    defer { end(ticket) }
    do {
      let files = try await drafts.delete(draft.id, revision: revision, owner: owner)
      for file in files { try? attachments.remove(file, owner: owner.id) }
      let local = try await drafts.drafts(owner: owner).drafts.filter {
        $0.unsent?.auxiliary == true
      }
      if accepts(ticket) { localCopies = local }
      return true
    } catch {
      return false
    }
  }
  public func saveLocalCopy(
    content: UnsentContent, source: UnsentPost?, kind: UnsentKind, date: Date,
    existing: Draft? = nil
  ) async -> Draft? {
    guard let ticket = begin(clearReadFailure: false) else { return nil }
    localCopyResult = nil
    defer { end(ticket) }
    do {
      let operation: UnsentOperation
      if kind == .scheduled {
        let seconds = try ScheduleTime.seconds(date, now: Date())
        operation = source.map { .editScheduled($0.id, seconds) } ?? .createScheduled(seconds)
      } else {
        operation = source.map { .editDraft($0.id) } ?? .createDraft
      }
      let saved = try await auxiliary(
        content: content, operation: operation, expected: source.map { [$0] } ?? [],
        existing: existing)
      let local = try await drafts.drafts(owner: owner).drafts.filter {
        $0.unsent?.auxiliary == true
      }
      guard accepts(ticket) else { return nil }
      localCopies = local
      localCopyResult = LocalCopyResult(saved: true)
      return saved
    } catch {
      guard accepts(ticket) else { return nil }
      localCopyResult = LocalCopyResult(saved: false)
      return nil
    }
  }
  /// The loaded list, when there is one, narrows a lost create's candidates later.
  private func baseline(_ kind: UnsentKind) -> [UnsentPost]? {
    guard loaded else { return nil }
    return kind == .draft ? xDrafts : scheduled
  }
  private func auxiliary(
    content: UnsentContent, operation: UnsentOperation, expected: [UnsentPost],
    existing: Draft? = nil, initial: Draft? = nil
  ) async throws -> Draft {
    let restored: Draft?
    if let initial {
      restored = initial
    } else if let source = expected.first, source.kind == .draft, !content.hasMedia,
      content.thread?.isEmpty == true
    {
      let value = UnsentPost(
        id: source.id, kind: .draft, content: content, authorID: source.authorID)
      restored = try UnsentCoordinator.localDraft(for: value, owner: owner)
    } else {
      restored = nil
    }
    if let existing {
      if existing.unsent?.locksSending == true { return existing }
      let receipt = UnsentPublication(
        owner: owner, draftID: existing.id, operation: operation,
        content: content, baselineIDs: nil, auxiliary: true, targets: expected)
      var carrier = existing
      carrier.text = content.text ?? existing.text
      if let restored {
        carrier.target = restored.target
        carrier.options = restored.options
      }
      return try await journal.stage(receipt, draft: carrier, owner: owner)
    }
    if let retained = try await drafts.drafts(owner: owner).drafts.first(where: {
      $0.unsent?.operation == operation && $0.unsent?.auxiliary == true
        && $0.unsent?.locksSending == true
    }) {
      return retained
    }
    let draft = try await drafts.save(
      restored ?? Draft(owner: owner.id, target: .newPost, text: content.text ?? ""), owner: owner)
    let ready = UnsentPublication(
      owner: owner, draftID: draft.id, operation: operation, content: content,
      baselineIDs: nil, auxiliary: true, targets: expected)
    return try await journal.stage(ready, draft: draft, owner: owner)
  }
}
