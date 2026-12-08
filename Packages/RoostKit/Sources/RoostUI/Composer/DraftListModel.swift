public import Foundation
public import Observation
public import RoostApplication
import RoostDiagnostics
public import RoostDomain
public import RoostIdentity
import RoostMedia
import RoostText

/// Edits one draft. Saving carries the revision the editor started from, so a newer save made
/// elsewhere is reported as a conflict and the text on screen is kept. Attachments are copied
/// into the account's attachment directory before they join the draft. Posting saves the draft
/// first and sends it through the account's publish coordinator; only a post X confirmed removes
/// the draft. HEIF/HEIC photos are prepared as JPEG; unsupported attachments stay drafts.

public struct DraftActivity: Identifiable {
  public var id: UUID { draft.id }
  public let draft: Draft
  public let publication: PublishTaskSnapshot?
  public let saved: Bool
  public var canOpen: Bool {
    if case .completed? = publication?.phase { return false }
    return saved
  }
  public var canDelete: Bool {
    saved && publication?.phase.isRunning != true && publication?.publicationAttempt == nil
  }
}

@MainActor @Observable
public final class DraftListModel: Identifiable {
  public private(set) var drafts: [Draft] = [] {
    didSet { refreshActivities() }
  }
  public private(set) var threads: [ThreadDraft] = [] {
    didSet { refreshCurrentThreads() }
  }
  public private(set) var unreadable = 0
  public private(set) var failed = false
  public private(set) var deletionFailed = false
  public private(set) var loading = false
  public private(set) var publications: [PublishTaskSnapshot] = [] {
    didSet { refreshActivities() }
  }
  public private(set) var threadPublications: [ThreadPublishSnapshot] = [] {
    didSet { refreshCurrentThreads() }
  }
  public private(set) var committingDeletions = false
  private enum PendingDeletion {
    case post(Draft)
    case thread(ThreadDraft)
    var id: UUID {
      switch self {
      case .post(let draft): draft.id
      case .thread(let group): group.id
      }
    }
  }
  private var pendingDeletions: [PendingDeletion] = [] {
    didSet {
      refreshActivities()
      refreshCurrentThreads()
    }
  }
  public var canUndoDeletion: Bool { !pendingDeletions.isEmpty && !committingDeletions }
  private var pendingIDs: Set<UUID> { Set(pendingDeletions.map(\.id)) }
  @ObservationIgnored private let store: any DraftStoring
  @ObservationIgnored private let publishing: PublishCoordinator?
  @ObservationIgnored private let threadPublishing: ThreadPublishCoordinator?
  @ObservationIgnored private let threadStore: (any ThreadDraftStoring)?
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private var presentation = UUID()
  /// Saved drafts already handed to the coordinators, so a reload restores only new or
  /// changed ones instead of broadcasting every row again.
  @ObservationIgnored private var restoredDrafts: [UUID: Draft] = [:]
  @ObservationIgnored private var restoredThreads: [UUID: ThreadDraft] = [:]
  public let owner: AccountRef
  public let unsent: UnsentPostsModel?

  /// One row per intent. A coordinator update enriches its saved draft instead of appearing
  /// again in a separate queue. Completed session activity remains visible after cleanup.
  /// Rebuilt when its inputs change, so the drafts page reads it without sorting again.
  public private(set) var activities: [DraftActivity] = []
  public private(set) var currentThreads: [ThreadDraft] = []

  private func refreshActivities() {
    let pendingIDs = pendingIDs
    var snapshots = Dictionary(uniqueKeysWithValues: publications.map { ($0.id, $0) })
    var rows = drafts.map { draft in
      let snapshot = snapshots.removeValue(forKey: draft.id)
      let latest =
        snapshot.map { $0.draft.updatedAt >= draft.updatedAt ? $0.draft : draft } ?? draft
      return DraftActivity(draft: latest, publication: snapshot, saved: true)
    }
    rows += snapshots.values.map { DraftActivity(draft: $0.draft, publication: $0, saved: false) }
    activities = rows.filter { !pendingIDs.contains($0.id) }.sorted {
      $0.draft.updatedAt != $1.draft.updatedAt
        ? $0.draft.updatedAt > $1.draft.updatedAt : $0.id.uuidString < $1.id.uuidString
    }
  }
  private func refreshCurrentThreads() {
    let pendingIDs = pendingIDs
    currentThreads = threads.filter { !pendingIDs.contains($0.id) }.map { thread in
      threadPublications.first { $0.id == thread.id }?.group ?? thread
    }.sorted {
      $0.updatedAt != $1.updatedAt
        ? $0.updatedAt > $1.updatedAt : $0.id.uuidString < $1.id.uuidString
    }
  }

  public init(
    owner: AccountRef, store: any DraftStoring,
    publishing: PublishCoordinator? = nil, threadPublishing: ThreadPublishCoordinator? = nil,
    threadStore: (any ThreadDraftStoring)? = nil, unsent: UnsentPostsModel? = nil
  ) {
    self.owner = owner
    self.store = store
    self.publishing = publishing
    self.threadPublishing = threadPublishing
    self.threadStore = threadStore
    self.unsent = unsent
  }

  public func stop() {
    pendingDeletions = []
    presentation = UUID()
    generation = UUID()
    drafts = []
    threads = []
    unreadable = 0
    loading = false
    publications = []
    threadPublications = []
    deletionFailed = false
    restoredDrafts = [:]
    restoredThreads = [:]
  }

  public func observePublications() async {
    guard let publishing else { return }
    let ticket = presentation
    for await values in await publishing.updates(owner: owner) {
      guard !Task.isCancelled, presentation == ticket else { return }
      publications = values.filter {
        $0.owner == owner && $0.draft.threadID == nil
      }
    }
  }

  public func observeThreads() async {
    guard let threadPublishing else { return }
    let ticket = presentation
    for await values in await threadPublishing.updates(owner: owner) {
      guard !Task.isCancelled, presentation == ticket else { return }
      threadPublications = values.filter { $0.owner == owner }
    }
  }

  /// Remove rows from this presentation first. Files and durable records stay untouched
  /// until the list closes, so Undo also preserves uploaded copies and confirmed prefixes.
  public func stageDeletion(_ draft: Draft) {
    guard !committingDeletions, !pendingIDs.contains(draft.id),
      let activity = activities.first(where: { $0.id == draft.id }),
      activity.draft == draft, activity.canDelete
    else { return }
    pendingDeletions.append(.post(draft))
  }
  public func canDelete(_ thread: ThreadDraft) -> Bool {
    guard threadStore != nil, thread.owner == owner.id, thread.revision != nil,
      currentThreads.contains(thread), !committingDeletions
    else { return false }
    switch threadPublications.first(where: { $0.id == thread.id })?.phase {
    case .uncertain?, .needsVerification?: return false
    default: return threadPublications.first(where: { $0.id == thread.id })?.phase.isRunning != true
    }
  }
  public func stageDeletion(_ thread: ThreadDraft) {
    guard !pendingIDs.contains(thread.id), canDelete(thread) else { return }
    pendingDeletions.append(.thread(thread))
  }
  public func undoDeletion() {
    guard canUndoDeletion else { return }
    pendingDeletions.removeLast()
  }
  public func commitDeletions(attachments: any AttachmentStoring) async -> Bool {
    guard !committingDeletions else { return false }
    let pending = pendingDeletions
    guard !pending.isEmpty else { return true }
    committingDeletions = true
    defer { committingDeletions = false }
    pendingDeletions = []
    var failed = false
    var removed = Set<UUID>()
    for removal in pending {
      switch removal {
      case .post(let draft):
        await delete(draft, attachments: attachments, reload: false)
        failed = failed || deletionFailed
        if !deletionFailed { removed.insert(draft.id) }
      case .thread(let thread):
        do {
          guard let threadStore else { throw DraftError.notFound }
          let files = try await threadStore.delete(thread, owner: owner)
          for file in files { try? attachments.remove(file, owner: owner.id) }
          removed.insert(thread.id)
        } catch { failed = true }
      }
    }
    // Removed rows leave the loaded list directly; only a failure reads the store again,
    // so the rows that are still saved come back.
    drafts.removeAll { removed.contains($0.id) }
    threads.removeAll { removed.contains($0.id) }
    if failed { await load() }
    deletionFailed = failed
    return !failed
  }

  public func stopThread(_ id: UUID) async { await threadPublishing?.stop(id, owner: owner) }

  public func cancelPublication(_ id: UUID) async {
    _ = await publishing?.cancel(id, owner: owner)
  }

  public var hasCompletedActivity: Bool {
    unreadable == 0
      && activities.contains {
        guard !$0.saved else { return false }
        if case .completed? = $0.publication?.phase { return true }
        return false
      }
  }
  public func clearCompletedActivity() async {
    await publishing?.dismissCompletedActivity(owner: owner)
  }

  public func load() async {
    let ticket = UUID()
    generation = ticket
    loading = true
    defer { if generation == ticket { loading = false } }
    do {
      let batch = try await store.drafts(owner: owner)
      guard generation == ticket, !Task.isCancelled else { return }
      let savedDrafts = batch.drafts.filter { $0.owner == owner.id }
        .sorted {
          $0.updatedAt != $1.updatedAt
            ? $0.updatedAt > $1.updatedAt : $0.id.uuidString < $1.id.uuidString
        }
      let savedThreads = batch.threads.filter { $0.owner == owner.id }
      if let publishing {
        for draft in savedDrafts where restoredDrafts[draft.id] != draft {
          guard generation == ticket, !Task.isCancelled else { return }
          _ = try await publishing.restore(draft, owner: owner)
          restoredDrafts[draft.id] = draft
        }
      }
      if let threadPublishing {
        for thread in savedThreads where restoredThreads[thread.id] != thread {
          guard generation == ticket, !Task.isCancelled else { return }
          _ = try await threadPublishing.restore(thread, owner: owner)
          restoredThreads[thread.id] = thread
        }
      }
      guard generation == ticket, !Task.isCancelled else { return }
      drafts = savedDrafts
      threads = savedThreads
      unreadable = batch.unreadable.count
      failed = false
    } catch {
      guard generation == ticket, !Task.isCancelled else { return }
      // The rows already listed stay; the failure shows beside them.
      failed = true
    }
  }

  public func delete(
    _ draft: Draft, attachments: any AttachmentStoring, reload: Bool = true
  ) async {
    deletionFailed = false
    guard draft.owner == owner.id, let revision = draft.revision
    else {
      deletionFailed = true
      return
    }
    if let snapshot = await publishing?.task(draft.id, owner: owner),
      snapshot.phase.isRunning || snapshot.publicationAttempt != nil
    {
      deletionFailed = true
      return
    }
    do {
      // Only attachments no other row still references come back for deletion.
      let files = try await store.delete(draft.id, revision: revision, owner: owner)
      for attachment in files { try? attachments.remove(attachment, owner: owner.id) }
    } catch { deletionFailed = true }
    if reload { await load() }
  }
}
