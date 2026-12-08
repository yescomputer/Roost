public import Foundation
public import Observation
public import RoostApplication
public import RoostDomain
public import RoostIdentity

@MainActor @Observable
public final class ThreadComposerModel {
  var sendDelay: SendDelayController
  public let owner: AccountRef
  public private(set) var group: ThreadDraft
  public private(set) var publication: ThreadPublishSnapshot?
  public private(set) var busy = false
  public private(set) var failed = false
  public private(set) var conflict = false
  public private(set) var deleted = false
  public private(set) var textEdits: [UUID: String] = [:]
  public func text(for id: UUID) -> String {
    textEdits[id] ?? group.items.first { $0.id == id }?.text ?? ""
  }
  public func setText(_ value: String, for id: UUID) {
    guard canEdit, let index = group.items.firstIndex(where: { $0.id == id }),
      index >= group.confirmed.count
    else { return }
    if value == group.items[index].text {
      textEdits.removeValue(forKey: id)
    } else {
      textEdits[id] = value
    }
  }
  /// Drops typed text that was not saved; saved parts and attachments stay.
  public func discardTextChanges() { textEdits.removeAll() }
  public func saveTextChanges() async -> Bool {
    guard !textEdits.isEmpty else { return !failed }
    guard canEdit else { return false }
    do {
      _ = try await save(group)
      return true
    } catch { return false }
  }
  public var isEmpty: Bool { Self.isBlank(editedGroup) }
  /// A new thread is saved blank as soon as it opens; discarding it removes the whole draft.
  public var savedIsEmpty: Bool { Self.isBlank(group) }
  /// The first unsent part with nothing in it, which keeps the thread from publishing.
  public var emptyPart: Int? {
    let items = editedGroup.items
    guard items.count >= 2, !isEmpty else { return nil }
    return items.indices.dropFirst(group.confirmed.count).first {
      items[$0].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && items[$0].allAttachments.isEmpty && items[$0].poll == nil
    }
  }
  private static func isBlank(_ thread: ThreadDraft) -> Bool {
    thread.confirmed.isEmpty
      && thread.items.allSatisfy {
        $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          && $0.allAttachments.isEmpty && $0.poll == nil
      }
  }
  public func finishEditing() async -> Bool {
    guard await saveTextChanges() else { return false }
    if isEmpty {
      await discardEmptyDraft()
      return deleted
    }
    return true
  }
  public func discardEmptyDraft() async {
    guard isEmpty, textEdits.isEmpty, !sendDelay.locksEditing, canEdit else { return }
    await deleteLocalDraft()
  }

  public func url(for attachment: DraftAttachment) -> URL? {
    try? attachments.url(for: attachment, owner: owner.id)
  }
  private var editedGroup: ThreadDraft {
    var next = group
    for index in next.items.indices where index >= next.confirmed.count {
      if let text = textEdits[next.items[index].id] { next.items[index].text = text }
    }
    return next
  }
  public let publishingAvailable: Bool
  public let mediaPolicy: PostMediaPolicy
  @ObservationIgnored private let threads: any ThreadDraftStoring
  @ObservationIgnored private let drafts: any DraftStoring
  @ObservationIgnored private let attachments: any AttachmentStoring
  @ObservationIgnored private let coordinator: ThreadPublishCoordinator
  @ObservationIgnored private let mentions: (any MentionSuggesting)?
  @ObservationIgnored private let uploads: PostUploadAvailability
  @ObservationIgnored private var generation = UUID()

  public init(
    owner: AccountRef, group: ThreadDraft? = nil, threads: any ThreadDraftStoring,
    drafts: any DraftStoring, attachments: any AttachmentStoring,
    coordinator: ThreadPublishCoordinator,
    publishingAvailable: Bool, mentions: (any MentionSuggesting)? = nil,
    mediaPolicy: PostMediaPolicy = .ordinary,
    uploads: PostUploadAvailability = PostUploadAvailability(gif: true, video: true)
  ) {
    self.owner = owner
    sendDelay = SendDelayController(owner: owner)
    self.group =
      group
      ?? ThreadDraft(
        owner: owner.id,
        items: (0..<2).map { _ in
          Draft(owner: owner.id, target: .newPost, text: "")
        })
    self.threads = threads
    self.drafts = drafts
    self.attachments = attachments
    self.coordinator = coordinator
    self.publishingAvailable = publishingAvailable
    self.mentions = mentions
    self.mediaPolicy = mediaPolicy
    self.uploads = uploads
  }
  public var isRunning: Bool { publication?.phase.isRunning == true }
  public var canEdit: Bool {
    guard !busy, !isRunning, group.revision != nil, !deleted else { return false }
    switch publication?.phase {
    case .uncertain?, .needsVerification?: return false
    default: return true
    }
  }
  public var canPublish: Bool {
    guard publishingAvailable, !busy, !isRunning, !group.isComplete, group.revision != nil
    else { return false }
    if case .uncertain? = publication?.phase { return false }
    if case .needsVerification? = publication?.phase { return true }
    return ThreadPublishCoordinator.unsupportedItem(in: editedGroup, mediaPolicy: mediaPolicy)
      == nil
  }
  public var canAdd: Bool { canEdit && group.items.count < ThreadDraft.maximumItems }
  /// The first unsent item after the root that still carries creation options. Publishing is
  /// blocked until its options are removed; the item editor offers that action.
  public var optionsBlockedPart: (index: Int, id: UUID)? {
    for (index, item) in editedGroup.items.enumerated()
    where index > 0 && index >= group.confirmed.count && !item.options.isDefault {
      return (index, item.id)
    }
    return nil
  }
  public func invalidate() {
    sendDelay.cancel()
    generation = UUID()
    busy = false
  }

  public func observe() async {
    let ticket = generation
    await reload()
    guard generation == ticket, !Task.isCancelled else { return }
    for await values in await coordinator.updates(owner: owner) {
      guard generation == ticket, !Task.isCancelled else { return }
      if let value = values.first(where: { $0.id == group.id }) { apply(value) }
    }
  }
  public func reload() async {
    guard !busy else { return }
    let ticket = generation
    busy = true
    defer { if generation == ticket { busy = false } }
    do {
      let saved: ThreadDraft
      if group.revision == nil {
        saved = try await threads.save(group, owner: owner)
      } else {
        saved = try await threads.read(group.id, owner: owner)
      }
      let state = try await coordinator.restore(saved, owner: owner)
      guard generation == ticket, !Task.isCancelled else { return }
      apply(state)
      failed = false
      conflict = false
    } catch {
      guard generation == ticket else { return }
      failed = true
    }
  }
  private func apply(_ value: ThreadPublishSnapshot) {
    guard value.owner == owner, value.id == group.id else { return }
    group = value.group
    publication = value
  }

  public func editor(for id: UUID) -> ComposerModel? {
    guard canEdit, let index = group.items.firstIndex(where: { $0.id == id }),
      index >= group.confirmed.count
    else { return nil }
    return ComposerModel(
      owner: owner, draft: editedGroup.items[index], drafts: drafts,
      attachments: attachments, mentionSource: mentions, threadMediaPolicy: mediaPolicy,
      uploads: uploads,
      allowsThreadRootOptions: index == 0 && editedGroup.confirmed.isEmpty,
      saveDraft: { [weak self] value in
        guard let self else { throw DraftError.superseded }
        return try await self.saveEdited(value)
      })
  }
  private func saveEdited(_ item: Draft) async throws -> Draft {
    guard canEdit, let index = group.items.firstIndex(where: { $0.id == item.id }),
      index >= group.confirmed.count, item.revision == group.items[index].revision,
      item.threadID == group.id
    else { throw DraftError.changed }
    textEdits.removeValue(forKey: item.id)
    var next = group
    next.items[index] = item
    let saved = try await save(next)
    guard let result = saved.items.first(where: { $0.id == item.id }) else {
      throw DraftError.changed
    }
    return result
  }
  private func save(_ proposed: ThreadDraft) async throws -> ThreadDraft {
    let ticket = generation
    busy = true
    defer { if generation == ticket { busy = false } }
    let capturedEdits = textEdits
    var next = proposed
    for index in next.items.indices where index >= next.confirmed.count {
      if let text = capturedEdits[next.items[index].id] { next.items[index].text = text }
    }
    next.updatedAt = Date()
    do {
      let saved = try await threads.save(next, owner: owner, cleaningWith: attachments)
      let state = try await coordinator.restore(saved, owner: owner)
      guard generation == ticket, !Task.isCancelled else { throw DraftError.superseded }
      apply(state)
      for (id, text) in capturedEdits where textEdits[id] == text {
        textEdits.removeValue(forKey: id)
      }
      failed = false
      conflict = false
      return saved
    } catch {
      if generation == ticket {
        failed = true
        conflict = error as? DraftError == .changed
      }
      throw error
    }
  }
  /// Structural edits show at once; the save follows, and a failed save restores the saved
  /// thread with its notice.
  private func change(_ next: ThreadDraft) async {
    let before = group
    group = next
    do { _ = try await save(next) } catch { if group == next { group = before } }
  }
  public func add() async {
    guard canAdd else { return }
    var next = group
    next.items.append(Draft(owner: owner.id, target: .newPost, text: ""))
    await change(next)
  }
  public func remove(_ offsets: IndexSet) async {
    guard canEdit, !offsets.isEmpty,
      offsets.allSatisfy({
        group.items.indices.contains($0)
          && $0 >= group.confirmed.count
      }), group.items.count > offsets.count
    else { return }
    var next = group
    for index in offsets.sorted(by: >) { next.items.remove(at: index) }
    await change(next)
  }
  public func move(_ offsets: IndexSet, to destination: Int) async {
    guard canEdit, !offsets.isEmpty, destination >= group.confirmed.count,
      destination <= group.items.count,
      offsets.allSatisfy({ group.items.indices.contains($0) && $0 >= group.confirmed.count })
    else { return }
    var next = group
    let values = offsets.sorted().map { next.items[$0] }
    for index in offsets.sorted(by: >) { next.items.remove(at: index) }
    let insertion = destination - offsets.filter { $0 < destination }.count
    next.items.insert(contentsOf: values, at: insertion)
    await change(next)
  }
  public func start() async {
    guard await saveTextChanges(), canPublish else { return }
    let ticket = generation
    busy = true
    defer { if generation == ticket { busy = false } }
    do {
      let state = try await coordinator.start(group, owner: owner)
      guard generation == ticket else { return }
      apply(state)
      failed = false
    } catch {
      guard generation == ticket else { return }
      failed = true
      conflict = error as? DraftError == .changed
    }
  }
  public func stopAfterCurrent() async { await coordinator.stop(group.id, owner: owner) }
  public func recover(_ post: PostIdentity, attempt: UUID) async {
    await resolve {
      try await coordinator.recover(group, candidate: post, attempt: attempt, owner: owner)
    }
  }
  public func acknowledgeNotSent(attempt: UUID) async {
    await resolve {
      try await coordinator.acknowledgeNotSent(group, attempt: attempt, owner: owner)
    }
  }
  private func resolve(_ action: () async throws -> ThreadPublishSnapshot) async {
    guard !busy, !isRunning else { return }
    let ticket = generation
    busy = true
    defer { if generation == ticket { busy = false } }
    do {
      let state = try await action()
      guard generation == ticket else { return }
      apply(state)
      failed = false
      conflict = false
    } catch {
      if generation == ticket { failed = true }
    }
  }
  public func deleteLocalDraft() async {
    guard canEdit else { return }
    let ticket = generation
    busy = true
    defer { if generation == ticket { busy = false } }
    do {
      let files = try await threads.delete(group, owner: owner)
      for file in files { try? attachments.remove(file, owner: owner.id) }
      if generation == ticket { deleted = true }
    } catch { if generation == ticket { failed = true } }
  }
}
