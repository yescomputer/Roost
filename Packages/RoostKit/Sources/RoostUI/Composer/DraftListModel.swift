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
    didSet {
      var byID: [UUID: ThreadPublishSnapshot] = [:]
      byID.reserveCapacity(threadPublications.count)
      for snapshot in threadPublications { byID[snapshot.id] = snapshot }
      threadPublicationsByID = byID
      refreshCurrentThreads()
    }
  }
  /// Threads still to finish; one posted in full belongs with the post activity.
  public var openThreads: [ThreadDraft] { currentThreads.filter { !$0.isComplete } }
  public var postedThreads: [ThreadDraft] { currentThreads.filter(\.isComplete) }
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
      pendingIDs = Set(pendingDeletions.map(\.id))
      refreshActivities()
      refreshCurrentThreads()
    }
  }
  public var canUndoDeletion: Bool { !pendingDeletions.isEmpty && !committingDeletions }
  /// Rises with each removal staged for Undo.
  public var pendingDeletionCount: Int { pendingDeletions.count }
  @ObservationIgnored private var pendingIDs: Set<UUID> = []
  @ObservationIgnored private let store: any DraftStoring
  @ObservationIgnored private let publishing: PublishCoordinator?
  @ObservationIgnored private let threadPublishing: ThreadPublishCoordinator?
  @ObservationIgnored private let threadStore: (any ThreadDraftStoring)?
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private var presentation = UUID()
  @ObservationIgnored private var activitiesByID: [UUID: DraftActivity] = [:]
  @ObservationIgnored private var currentThreadsByID: [UUID: ThreadDraft] = [:]
  @ObservationIgnored private var threadPublicationsByID: [UUID: ThreadPublishSnapshot] = [:]
  public let owner: AccountRef
  public let unsent: UnsentPostsModel?

  /// One row per intent. A coordinator update enriches its saved draft instead of appearing
  /// again in a separate queue. Completed session activity remains visible after cleanup.
  /// Rebuilt when its inputs change, so the drafts page reads it without sorting again.
  public private(set) var activities: [DraftActivity] = []
  public private(set) var currentThreads: [ThreadDraft] = []

  public func threadPublication(for id: UUID) -> ThreadPublishSnapshot? {
    access(keyPath: \.threadPublications)
    return threadPublicationsByID[id]
  }

  private func refreshActivities() {
    var snapshots: [UUID: PublishTaskSnapshot] = [:]
    snapshots.reserveCapacity(publications.count)
    for snapshot in publications { snapshots[snapshot.id] = snapshot }
    var rows: [DraftActivity] = []
    rows.reserveCapacity(drafts.count + snapshots.count)
    for draft in drafts {
      let snapshot = snapshots.removeValue(forKey: draft.id)
      if pendingIDs.contains(draft.id) { continue }
      let latest =
        snapshot.map { $0.draft.updatedAt >= draft.updatedAt ? $0.draft : draft } ?? draft
      rows.append(DraftActivity(draft: latest, publication: snapshot, saved: true))
    }
    for snapshot in snapshots.values where !pendingIDs.contains(snapshot.id) {
      rows.append(DraftActivity(draft: snapshot.draft, publication: snapshot, saved: false))
    }
    rows.sort {
      $0.draft.updatedAt != $1.draft.updatedAt
        ? $0.draft.updatedAt > $1.draft.updatedAt : $0.id.uuidString < $1.id.uuidString
    }
    var byID: [UUID: DraftActivity] = [:]
    byID.reserveCapacity(rows.count)
    for row in rows { byID[row.id] = row }
    activitiesByID = byID
    activities = rows
  }
  private func refreshCurrentThreads() {
    var rows: [ThreadDraft] = []
    rows.reserveCapacity(threads.count)
    for thread in threads where !pendingIDs.contains(thread.id) {
      rows.append(threadPublicationsByID[thread.id]?.group ?? thread)
    }
    rows.sort {
      $0.updatedAt != $1.updatedAt
        ? $0.updatedAt > $1.updatedAt : $0.id.uuidString < $1.id.uuidString
    }
    var byID: [UUID: ThreadDraft] = [:]
    byID.reserveCapacity(rows.count)
    for row in rows { byID[row.id] = row }
    currentThreadsByID = byID
    currentThreads = rows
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
  }

  public func observePublications() async {
    guard let publishing else { return }
    let ticket = presentation
    for await values in await publishing.updates(owner: owner) {
      guard !Task.isCancelled, presentation == ticket else { return }
      let next = values.filter { $0.owner == owner && $0.draft.threadID == nil }
      if publications != next { publications = next }
    }
  }

  public func observeThreads() async {
    guard let threadPublishing else { return }
    let ticket = presentation
    for await values in await threadPublishing.updates(owner: owner) {
      guard !Task.isCancelled, presentation == ticket else { return }
      let next = values.filter { $0.owner == owner }
      if threadPublications != next { threadPublications = next }
    }
  }

  /// Remove rows from this presentation first. Files and durable records stay untouched
  /// until the list closes, so Undo also preserves uploaded copies and confirmed prefixes.
  public func stageDeletion(_ draft: Draft) {
    guard !committingDeletions, !pendingIDs.contains(draft.id),
      let activity = activitiesByID[draft.id],
      activity.draft == draft, activity.canDelete
    else { return }
    pendingDeletions.append(.post(draft))
  }
  public func canDelete(_ thread: ThreadDraft) -> Bool {
    access(keyPath: \.currentThreads)
    access(keyPath: \.threadPublications)
    guard threadStore != nil, thread.owner == owner.id, thread.revision != nil,
      !committingDeletions, currentThreadsByID[thread.id] == thread
    else { return false }
    switch threadPublicationsByID[thread.id]?.phase {
    case .uncertain?, .needsVerification?: return false
    case let phase?: return !phase.isRunning
    case nil: return true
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
    let posts = store as? any DraftBatchDeleting
    let groups = threadStore as? any DraftBatchDeleting
    var removed: Set<UUID> = []
    if pending.count == 1 {
      removed = await deleteIndividually(pending, attachments: attachments)
    } else if let posts, posts.batchDeletionStoreID == groups?.batchDeletionStoreID {
      removed = await commit(pending, using: posts, attachments: attachments)
    } else {
      // Wrappers or separate stores cannot safely share one transaction.
      var singles: [PendingDeletion] = []
      var threads: [PendingDeletion] = []
      for removal in pending {
        switch removal {
        case .post: singles.append(removal)
        case .thread: threads.append(removal)
        }
      }
      removed = await commit(singles, using: posts, attachments: attachments)
      removed.formUnion(await commit(threads, using: groups, attachments: attachments))
    }
    let failed = removed.count != pending.count
    drafts.removeAll { removed.contains($0.id) }
    threads.removeAll { removed.contains($0.id) }
    if failed { await load() }
    deletionFailed = failed
    return !failed
  }

  private func commit(
    _ pending: [PendingDeletion], using batchStore: (any DraftBatchDeleting)?,
    attachments: any AttachmentStoring
  ) async -> Set<UUID> {
    guard !pending.isEmpty, !Task.isCancelled else { return [] }
    guard let batchStore else { return await deleteIndividually(pending, attachments: attachments) }
    var posts: [DraftDeletionTarget] = []
    var threads: [ThreadDraft] = []
    var eligible: [PendingDeletion] = []
    for removal in pending {
      switch removal {
      case .post(let draft):
        guard let revision = await deletableRevision(draft) else { continue }
        posts.append(DraftDeletionTarget(id: draft.id, revision: revision))
      case .thread(let thread):
        guard thread.owner == owner.id, thread.revision != nil else { continue }
        threads.append(thread)
      }
      eligible.append(removal)
    }
    guard !eligible.isEmpty else { return [] }
    do {
      let files = try await batchStore.deleteBatch(
        DraftBatchDeletionRequest(drafts: posts, threads: threads), owner: owner)
      await ComposerAttachmentIO.removeFiles(files, owner: owner.id, from: attachments)
      return Set(eligible.map(\.id))
    } catch {
      guard !Task.isCancelled, !(error is CancellationError), (error as? DraftError) != .superseded
      else { return [] }
      // The transaction rolled back. Retry individually so a stale revision only prevents
      // deletion of the item that changed in another window.
      return await deleteIndividually(eligible, attachments: attachments)
    }
  }

  private func deleteIndividually(
    _ removals: [PendingDeletion],
    attachments: any AttachmentStoring
  ) async -> Set<UUID> {
    var removed = Set<UUID>()
    for removal in removals {
      switch removal {
      case .post(let draft):
        await delete(draft, attachments: attachments, reload: false)
        if !deletionFailed { removed.insert(draft.id) }
      case .thread(let thread):
        do {
          guard let threadStore else { throw DraftError.notFound }
          let files = try await threadStore.delete(thread, owner: owner)
          await ComposerAttachmentIO.removeFiles(files, owner: owner.id, from: attachments)
          removed.insert(thread.id)
        } catch { continue }
      }
    }
    return removed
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
      if let publishing, !savedDrafts.isEmpty {
        guard generation == ticket, !Task.isCancelled else { return }
        try await publishing.restore(
          savedDrafts, owner: owner, snapshot: batch.publicationSnapshot)
      }
      if let threadPublishing, !savedThreads.isEmpty {
        guard generation == ticket, !Task.isCancelled else { return }
        try await threadPublishing.restore(
          savedThreads, owner: owner, snapshot: batch.publicationSnapshot)
      }
      guard generation == ticket, !Task.isCancelled else { return }
      if drafts != savedDrafts { drafts = savedDrafts }
      if threads != savedThreads { threads = savedThreads }
      unreadable = batch.unreadable.count
      failed = false
    } catch {
      guard generation == ticket, !Task.isCancelled else { return }
      // The rows already listed stay; the failure shows beside them.
      failed = true
    }
  }

  private func deletableRevision(_ draft: Draft) async -> UUID? {
    guard draft.owner == owner.id, let revision = draft.revision else { return nil }
    if let snapshot = await publishing?.task(draft.id, owner: owner),
      snapshot.phase.isRunning || snapshot.publicationAttempt != nil
    {
      return nil
    }
    return revision
  }

  public func delete(
    _ draft: Draft, attachments: any AttachmentStoring, reload: Bool = true
  ) async {
    deletionFailed = false
    guard let revision = await deletableRevision(draft) else {
      deletionFailed = true
      return
    }
    do {
      // Only attachments no other row still references come back for deletion.
      let files = try await store.delete(draft.id, revision: revision, owner: owner)
      await ComposerAttachmentIO.removeFiles(files, owner: owner.id, from: attachments)
    } catch { deletionFailed = true }
    if reload { await load() }
  }
}
