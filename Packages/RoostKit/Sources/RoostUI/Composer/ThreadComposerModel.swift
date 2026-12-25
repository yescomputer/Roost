public import Foundation
public import Observation
public import RoostApplication
public import RoostDomain
public import RoostIdentity
import RoostText

@MainActor @Observable
public final class ThreadComposerModel {
  var sendDelay: SendDelayController
  public let owner: AccountRef
  public private(set) var group: ThreadDraft {
    didSet {
      guard group != oldValue else { return }
      syncItemSlots(previousItems: oldValue.items)
      refreshDerivedState()
    }
  }
  public private(set) var publication: ThreadPublishSnapshot? {
    didSet {
      guard publication != oldValue else { return }
      refreshDerivedState()
    }
  }
  public private(set) var busy = false {
    didSet {
      guard busy != oldValue else { return }
      refreshDerivedState()
    }
  }
  public private(set) var failed = false
  public private(set) var conflict = false
  public private(set) var deleted = false {
    didSet {
      guard deleted != oldValue else { return }
      refreshDerivedState()
    }
  }
  /// Observed as a whole; part views read one item via `text(for:)` and `remaining(for:)` so
  /// typing in one part never invalidates sibling parts or the enclosing editor.
  @ObservationIgnored private var storedTextEdits: [UUID: String] = [:]
  public private(set) var textEdits: [UUID: String] {
    get {
      access(keyPath: \.textEdits)
      return storedTextEdits
    }
    set {
      let old = storedTextEdits
      withMutation(keyPath: \.textEdits) { storedTextEdits = newValue }
      publishChangedEdits(from: old, to: newValue)
      refreshDerivedState()
    }
  }
  /// Flips only when unsaved text transitions between empty and non-empty.
  public private(set) var hasUnsavedText = false
  /// True while this thread came from continuing an unsaved post and has not been explicitly
  /// saved or started yet; closing asks whether to save or discard the whole thread.
  public private(set) var hasUnsavedContinuation = false {
    didSet {
      guard hasUnsavedContinuation != oldValue else { return }
      refreshDerivedState()
    }
  }
  /// True when closing the editor should ask before saving or discarding unsaved work.
  public private(set) var needsCloseConfirmation = false
  /// Whether discarding on close deletes the entire local thread instead of reverting text edits.
  public var discardsWholeThreadOnClose: Bool { savedIsEmpty || hasUnsavedContinuation }
  /// The first unsent part with nothing in it, which keeps the thread from publishing.
  public private(set) var emptyPart: Int? = nil
  public private(set) var canPublish = false
  static let asyncLengthUTF8Threshold = ComposerTextCounting.synchronousByteLimit
  @ObservationIgnored private let textSlots = KeyedObservation<UUID, String>()
  @ObservationIgnored private let remainingSlots = KeyedObservation<UUID, Int>()
  @ObservationIgnored private var itemStates: [UUID: PartLengthState] = [:]
  @ObservationIgnored private var pendingLengthIDs: [UUID] = []
  @ObservationIgnored private var lengthTask: Task<Void, Never>?
  @ObservationIgnored private let measureRemaining: (String) -> Int
  @ObservationIgnored private let measureLongRemaining: (@Sendable (String) async -> Int)?

  // Text shares its buffer with the current draft or edit. Moving an item or
  // committing the same text keeps both its display and submission counts.
  private nonisolated struct PartInput: Equatable, Sendable {
    let text: String
    let videoSource: DraftVideoSource?

    @concurrent
    func counts(using measure: @Sendable (String) async -> Int) async -> (Int, Int) {
      let raw = await measure(text)
      guard !Task.isCancelled, let videoSource else { return (raw, raw) }
      let submitted = videoSource.compose(text)
      return (raw, submitted == text ? raw : await measure(submitted))
    }

    var needsBackgroundCount: Bool {
      ComposerTextCounting.requiresAsynchronousMeasurement(text, videoSource: videoSource)
    }
  }

  private struct PartLengthState {
    let input: PartInput
    var raw: Int?
    var submitted: Int?
  }

  private static func isBlankText(_ text: String) -> Bool {
    if let first = text.utf8.first, first > 0x20, first < 0x7F { return false }
    return !text.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
  }

  private func currentText(for id: UUID) -> String {
    if let edit = storedTextEdits[id] { return edit }
    return group.items.first { $0.id == id }?.text ?? ""
  }

  public func text(for id: UUID) -> String {
    textSlots.value(for: id, current: currentText(for: id)) ?? ""
  }

  /// Only the edited part observes its pending and completed count.
  func displayRemaining(for id: UUID) -> Int? {
    remainingSlots.value(for: id, current: itemStates[id]?.raw)
  }

  public func remaining(for id: UUID) -> Int {
    displayRemaining(for: id) ?? measureRemaining(currentText(for: id))
  }

  subscript(partText id: UUID) -> String {
    get { text(for: id) }
    set { setText(newValue, for: id) }
  }

  public func setText(_ value: String, for id: UUID) {
    guard canEdit, let index = group.items.firstIndex(where: { $0.id == id }),
      index >= group.confirmed.count
    else { return }
    let previous = currentText(for: id)
    if value == group.items[index].text {
      if storedTextEdits[id] != nil {
        withMutation(keyPath: \.textEdits) { _ = storedTextEdits.removeValue(forKey: id) }
      }
    } else if storedTextEdits[id] != value {
      withMutation(keyPath: \.textEdits) { storedTextEdits[id] = value }
    }
    if value != previous {
      textSlots.publish(id, value)
      updateLength(
        for: id, text: value, videoSource: group.items[index].videoSource, prioritize: true)
      refreshDerivedState()
    }
  }
  /// Drops typed text that was not saved; saved parts and attachments stay.
  public func discardTextChanges() {
    guard !storedTextEdits.isEmpty else { return }
    let old = storedTextEdits
    withMutation(keyPath: \.textEdits) { storedTextEdits.removeAll() }
    publishChangedEdits(from: old, to: storedTextEdits)
    refreshDerivedState()
  }
  public func saveTextChanges() async -> Bool {
    guard !storedTextEdits.isEmpty else { return !failed }
    guard canEdit else { return false }
    do {
      _ = try await save(group)
      return true
    } catch { return false }
  }
  public var isEmpty: Bool { computeIsEmpty() }
  /// A new thread is saved blank as soon as it opens; discarding it removes the whole draft.
  public var savedIsEmpty: Bool { Self.isBlank(group) }
  private func computeIsEmpty() -> Bool {
    group.confirmed.isEmpty
      && group.items.allSatisfy { item in
        let text = storedTextEdits[item.id] ?? item.text
        return Self.isBlankText(text) && item.allAttachments.isEmpty && item.poll == nil
      }
  }
  private func computeEmptyPart() -> Int? {
    let items = group.items
    guard items.count >= 2, !computeIsEmpty() else { return nil }
    return items.indices.dropFirst(group.confirmed.count).first { index in
      let item = items[index]
      let text = storedTextEdits[item.id] ?? item.text
      return Self.isBlankText(text) && item.allAttachments.isEmpty && item.poll == nil
    }
  }
  private var composingParts: Set<UUID> = []
  func setComposing(_ composing: Bool, part: UUID) {
    if composing { composingParts.insert(part) } else { composingParts.remove(part) }
    refreshDerivedState()
  }
  private func computeCanPublish() -> Bool {
    guard !group.items.contains(where: { composingParts.contains($0.id) }) else { return false }
    guard publishingAvailable, !busy, !isRunning, !group.isComplete, group.revision != nil
    else { return false }
    if case .uncertain? = publication?.phase { return false }
    if case .needsVerification? = publication?.phase { return true }
    guard (2...ThreadDraft.maximumItems).contains(group.items.count) else { return false }
    for (index, item) in group.items.enumerated().dropFirst(group.confirmed.count) {
      let text = storedTextEdits[item.id] ?? item.text
      guard let remaining = itemStates[item.id]?.submitted, remaining >= 0 else { return false }
      let submitted = item.videoSource?.compose(text) ?? text
      if !ThreadPublishCoordinator.isItemSupported(
        item, index: index, submittedText: submitted, remaining: remaining,
        mediaPolicy: mediaPolicy)
      {
        return false
      }
    }
    return true
  }
  private func publishChangedEdits(from old: [UUID: String], to new: [UUID: String]) {
    for (index, item) in group.items.enumerated() where old[item.id] != new[item.id] {
      let text = new[item.id] ?? item.text
      textSlots.publish(item.id, text)
      if index >= group.confirmed.count {
        updateLength(for: item.id, text: text, videoSource: item.videoSource)
      }
    }
  }

  private func syncItemSlots(previousItems: [Draft]) {
    let currentIDs = Set(group.items.map(\.id))
    for item in previousItems where !currentIDs.contains(item.id) {
      textSlots.publish(item.id, "")
      remainingSlots.publish(item.id, PostLength.limit)
      itemStates[item.id] = nil
    }
    for (index, item) in group.items.enumerated() {
      let text = storedTextEdits[item.id] ?? item.text
      textSlots.publish(item.id, text)
      if index < group.confirmed.count {
        itemStates[item.id] = nil
        remainingSlots.publish(item.id, nil)
      } else {
        updateLength(for: item.id, text: text, videoSource: item.videoSource)
      }
    }
    pendingLengthIDs.removeAll { itemStates[$0] == nil }
  }

  private func updateLength(
    for id: UUID, text: String, videoSource: DraftVideoSource?, prioritize: Bool = false
  ) {
    let input = PartInput(text: text, videoSource: videoSource)
    guard itemStates[id]?.input != input else { return }
    pendingLengthIDs.removeAll { $0 == id }
    if let measureLongRemaining, input.needsBackgroundCount {
      itemStates[id] = PartLengthState(input: input)
      remainingSlots.publish(id, nil)
      if prioritize { pendingLengthIDs.insert(id, at: 0) } else { pendingLengthIDs.append(id) }
      startLengthWorkerIfNeeded(using: measureLongRemaining)
    } else {
      let raw = measureRemaining(text)
      let submitted = videoSource?.compose(text) ?? text
      itemStates[id] = PartLengthState(
        input: input, raw: raw, submitted: submitted == text ? raw : measureRemaining(submitted))
      remainingSlots.publish(id, raw)
    }
  }

  private func cancelLengthWork() {
    lengthTask?.cancel()
    lengthTask = nil
    pendingLengthIDs.removeAll()
    itemStates.removeAll()
  }

  private func nextLengthJob() -> (id: UUID, input: PartInput)? {
    while !pendingLengthIDs.isEmpty {
      let id = pendingLengthIDs.removeFirst()
      if let state = itemStates[id], state.raw == nil { return (id, state.input) }
    }
    return nil
  }

  // One worker per thread. A later edit replaces its queued ID. An in-flight
  // result is valid only for the same part, text and attached video source.
  private func startLengthWorkerIfNeeded(using measure: @escaping @Sendable (String) async -> Int) {
    guard lengthTask == nil else { return }
    lengthTask = Task { [weak self] in
      defer { if !Task.isCancelled { self?.lengthTask = nil } }
      while !Task.isCancelled, let job = self?.nextLengthJob() {
        let (raw, submitted) = await job.input.counts(using: measure)
        guard !Task.isCancelled, let self, self.itemStates[job.id]?.input == job.input else {
          continue
        }
        self.itemStates[job.id] = PartLengthState(input: job.input, raw: raw, submitted: submitted)
        self.remainingSlots.publish(job.id, raw)
        self.refreshDerivedState()
      }
    }
  }

  private func refreshDerivedState() {
    let nextUnsaved = !storedTextEdits.isEmpty
    if nextUnsaved != hasUnsavedText { hasUnsavedText = nextUnsaved }
    let nextNeedsCloseConfirmation = !computeIsEmpty() && (nextUnsaved || hasUnsavedContinuation)
    if nextNeedsCloseConfirmation != needsCloseConfirmation {
      needsCloseConfirmation = nextNeedsCloseConfirmation
    }
    let nextEmptyPart = computeEmptyPart()
    if nextEmptyPart != emptyPart { emptyPart = nextEmptyPart }
    let nextCanPublish = computeCanPublish()
    if nextCanPublish != canPublish { canPublish = nextCanPublish }
  }
  private static func isBlank(_ thread: ThreadDraft) -> Bool {
    thread.confirmed.isEmpty
      && thread.items.allSatisfy {
        isBlankText($0.text) && $0.allAttachments.isEmpty && $0.poll == nil
      }
  }
  public func finishEditing() async -> Bool {
    if group.revision == nil, !isEmpty {
      do { _ = try await save(group) } catch { return false }
    } else {
      guard await saveTextChanges() else { return false }
    }
    if isEmpty {
      await discardEmptyDraft()
      return deleted
    }
    hasUnsavedContinuation = false
    return true
  }
  /// Discards unsaved work when leaving the editor: removes the whole local draft (and its
  /// unreferenced attachment files) when never explicitly saved, or drops only unsaved inline
  /// text edits when returning to an already-saved thread.
  @discardableResult
  public func discardOnClose() async -> Bool {
    discardTextChanges()
    if hasUnsavedContinuation && group.confirmed.isEmpty {
      if group.revision == nil {
        let files = group.items.flatMap(\.allAttachments)
        await ComposerAttachmentIO.removeFiles(files, owner: owner.id, from: attachments)
        cancelLengthWork()
        hasUnsavedContinuation = false
        deleted = true
        return true
      }
      await deleteLocalDraft()
      return deleted
    }
    await discardEmptyDraft()
    return true
  }
  public func discardEmptyDraft() async {
    guard isEmpty, storedTextEdits.isEmpty, !sendDelay.locksEditing, canEdit else { return }
    await deleteLocalDraft()
  }

  public func url(for attachment: DraftAttachment) -> URL? {
    try? attachments.url(for: attachment, owner: owner.id)
  }
  private var editedGroup: ThreadDraft {
    var next = group
    for index in next.items.indices where index >= next.confirmed.count {
      if let text = storedTextEdits[next.items[index].id] { next.items[index].text = text }
    }
    return next
  }
  public let publishingAvailable: Bool
  public let mediaPolicy: PostMediaPolicy
  @ObservationIgnored private let threads: any ThreadDraftStoring
  @ObservationIgnored private let drafts: any DraftStoring
  @ObservationIgnored let attachments: any AttachmentStoring
  @ObservationIgnored private let coordinator: ThreadPublishCoordinator
  @ObservationIgnored let mentions: (any MentionSuggesting)?
  @ObservationIgnored private let uploads: PostUploadAvailability
  @ObservationIgnored private var generation = UUID()

  public convenience init(
    owner: AccountRef, group: ThreadDraft? = nil, threads: any ThreadDraftStoring,
    drafts: any DraftStoring, attachments: any AttachmentStoring,
    coordinator: ThreadPublishCoordinator,
    publishingAvailable: Bool, mentions: (any MentionSuggesting)? = nil,
    mediaPolicy: PostMediaPolicy = .ordinary,
    uploads: PostUploadAvailability = PostUploadAvailability(gif: true, video: true)
  ) {
    self.init(
      owner: owner, group: group, threads: threads, drafts: drafts, attachments: attachments,
      coordinator: coordinator, publishingAvailable: publishingAvailable, mentions: mentions,
      mediaPolicy: mediaPolicy, uploads: uploads,
      measureRemaining: nil, measureLongRemaining: { PostLength.remaining($0) })
  }

  package init(
    owner: AccountRef, group: ThreadDraft? = nil, threads: any ThreadDraftStoring,
    drafts: any DraftStoring, attachments: any AttachmentStoring,
    coordinator: ThreadPublishCoordinator,
    publishingAvailable: Bool, mentions: (any MentionSuggesting)? = nil,
    mediaPolicy: PostMediaPolicy = .ordinary,
    uploads: PostUploadAvailability = PostUploadAvailability(gif: true, video: true),
    measureRemaining: ((String) -> Int)?,
    measureLongRemaining: (@Sendable (String) async -> Int)? = nil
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
    hasUnsavedContinuation = group.map { $0.revision == nil && !Self.isBlank($0) } ?? false
    self.threads = threads
    self.drafts = drafts
    self.attachments = attachments
    self.coordinator = coordinator
    self.publishingAvailable = publishingAvailable
    self.mentions = mentions
    self.mediaPolicy = mediaPolicy
    self.uploads = uploads
    self.measureRemaining = measureRemaining ?? { PostLength.remaining($0) }
    self.measureLongRemaining = measureLongRemaining
    syncItemSlots(previousItems: [])
    refreshDerivedState()
  }

  deinit { lengthTask?.cancel() }
  public var isRunning: Bool { publication?.phase.isRunning == true }
  public var canEdit: Bool {
    guard !busy, !isRunning, group.revision != nil, !deleted else { return false }
    switch publication?.phase {
    case .uncertain?, .needsVerification?: return false
    default: return true
    }
  }
  public var canAdd: Bool { canEdit && group.items.count < ThreadDraft.maximumItems }
  /// The first unsent item after the root that still carries creation options. Publishing is
  /// blocked until its options are removed; the item editor offers that action.
  public var optionsBlockedPart: (index: Int, id: UUID)? {
    for (index, item) in group.items.enumerated()
    where index > 0 && index >= group.confirmed.count && !item.options.isDefault {
      return (index, item.id)
    }
    return nil
  }
  public func invalidate() {
    sendDelay.cancel()
    generation = UUID()
    cancelLengthWork()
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
    let groupChanged = group != value.group
    group = value.group
    publication = value
    if !groupChanged {
      syncItemSlots(previousItems: group.items)
      refreshDerivedState()
    }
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
    let capturedEdits = storedTextEdits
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
      let keysToClear = capturedEdits.compactMap { id, text in
        storedTextEdits[id] == text ? id : nil
      }
      if !keysToClear.isEmpty {
        let oldEdits = storedTextEdits
        withMutation(keyPath: \.textEdits) {
          for id in keysToClear { storedTextEdits.removeValue(forKey: id) }
        }
        publishChangedEdits(from: oldEdits, to: storedTextEdits)
        refreshDerivedState()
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
  @discardableResult
  private func change(_ next: ThreadDraft) async -> Bool {
    let before = group
    group = next
    do {
      _ = try await save(next)
      return true
    } catch {
      if group == next { group = before }
      return false
    }
  }
  private(set) var lastAddedPartID: UUID?

  @discardableResult
  public func add() async -> UUID? {
    guard canAdd else { return nil }
    let added = Draft(owner: owner.id, target: .newPost, text: "")
    var next = group
    next.items.append(added)
    guard await change(next) else { return nil }
    guard group.items.contains(where: { $0.id == added.id }) else { return nil }
    lastAddedPartID = added.id
    return added.id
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
    hasUnsavedContinuation = false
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
      await ComposerAttachmentIO.removeFiles(files, owner: owner.id, from: attachments)
      if generation == ticket {
        cancelLengthWork()
        hasUnsavedContinuation = false
        deleted = true
      }
    } catch { if generation == ticket { failed = true } }
  }
}

nonisolated enum ThreadComposerScrollAnchor: Equatable, Sendable {
  case top
  case center
  case bottom
}

nonisolated struct ThreadComposerVerticalSpan: Equatable, Sendable {
  let minY: Double
  let maxY: Double
  var height: Double { max(0, maxY - minY) }
}

nonisolated struct ThreadComposerListViewport: Equatable, Sendable {
  let top: Double
  let bottom: Double
  static let zero = ThreadComposerListViewport(top: 0, bottom: 0)
  var visibleRange: ClosedRange<Double> { top...max(top, bottom) }
}

/// Stores measured row and editor spans off `@Observable` state so scrolling never invalidates
/// `ThreadComposerView.body`.
@MainActor final class ThreadComposerGeometryStore {
  var visibleRange: ClosedRange<Double> = 0...0
  var editorSpans: [UUID: ThreadComposerVerticalSpan] = [:]
  var rowSpans: [UUID: ThreadComposerVerticalSpan] = [:]
  var footerSpan: ThreadComposerVerticalSpan?

  func clear(_ id: UUID) {
    editorSpans.removeValue(forKey: id)
    rowSpans.removeValue(forKey: id)
  }
}

nonisolated enum ThreadComposerScrollPolicy {
  /// Decides whether and how to scroll the thread list so the focused part's text field and
  /// remaining count stay visible above the bottom tools without fighting caret tracking on
  /// tall multi-line drafts.
  static func anchor(
    editorSpan: ThreadComposerVerticalSpan?,
    rowSpan: ThreadComposerVerticalSpan?,
    visibleRange: ClosedRange<Double>
  ) -> ThreadComposerScrollAnchor? {
    let viewportHeight = visibleRange.upperBound - visibleRange.lowerBound
    guard viewportHeight > 0 else { return nil }
    guard let editor = editorSpan else { return .center }
    let tolerance = 1.0
    if editor.minY >= visibleRange.lowerBound - tolerance
      && editor.maxY <= visibleRange.upperBound + tolerance
    {
      return nil
    }
    if editor.height > viewportHeight {
      if editor.maxY > visibleRange.lowerBound && editor.minY < visibleRange.upperBound {
        return nil
      }
      return editor.maxY <= visibleRange.lowerBound ? .top : .bottom
    }
    let rowHeight = rowSpan?.height ?? editor.height
    if rowHeight <= viewportHeight {
      return editor.minY < visibleRange.lowerBound ? .top : .bottom
    }
    return .top
  }

  /// Returns the part ID whose focus/position should be restored after closing the detail sheet,
  /// only if the part still exists and remains editable.
  static func resumedPartID(
    previousFocusedID: UUID?,
    itemIDs: [UUID],
    confirmedCount: Int,
    canEdit: Bool
  ) -> UUID? {
    guard canEdit, let previousFocusedID,
      let index = itemIDs.firstIndex(of: previousFocusedID),
      index >= confirmedCount
    else { return nil }
    return previousFocusedID
  }

  /// Returns whether revealing the section footer at the bottom still leaves room for the
  /// newly added part's editor and remaining count inside the viewport.
  static func canRevealFooterWithEditor(
    editorSpan: ThreadComposerVerticalSpan?,
    footerSpan: ThreadComposerVerticalSpan?,
    visibleRange: ClosedRange<Double>
  ) -> Bool {
    let viewportHeight = visibleRange.upperBound - visibleRange.lowerBound
    guard viewportHeight > 0, let editorSpan else { return false }
    if let footerSpan {
      return footerSpan.maxY - editorSpan.minY <= viewportHeight + 1.0
    }
    return editorSpan.height < viewportHeight * 0.75
  }

  static let addPartRowID = "thread-add-part-row"
  static let emptyPartFooterID = "thread-empty-part-footer"

  /// Computes the `UnitPoint.y` for scrolling the trailing "Add to thread…" row so the section footer
  /// below it clears `visibleRange.upperBound` (above the bottom tools and keyboard).
  static func footerRevealAnchorY(
    footerSpan: ThreadComposerVerticalSpan?,
    visibleRange: ClosedRange<Double>
  ) -> Double {
    let viewportHeight = visibleRange.upperBound - visibleRange.lowerBound
    guard viewportHeight > 0 else { return 0.85 }
    let rowHeight = 44.0
    let neededBelow = (footerSpan?.height ?? 44.0) + 28.0
    let raw = 1.0 - neededBelow / max(1.0, viewportHeight - rowHeight)
    return min(0.85, max(0.0, raw))
  }

  /// Returns whether the empty-part footer is still unmeasured or clipped below `visibleRange`.
  static func needsFooterReveal(
    footerSpan: ThreadComposerVerticalSpan?,
    visibleRange: ClosedRange<Double>
  ) -> Bool {
    guard let footerSpan else { return true }
    return footerSpan.maxY > visibleRange.upperBound + 0.5
  }

  /// Returns the part ID to focus after adding a part, or `nil` when editing is currently
  /// unavailable.
  static func postAddFocusID(
    addedID: UUID?,
    canEdit: Bool,
    locksEditing: Bool,
    itemIDs: [UUID],
    confirmedCount: Int
  ) -> UUID? {
    guard !locksEditing else { return nil }
    return resumedPartID(
      previousFocusedID: addedID,
      itemIDs: itemIDs,
      confirmedCount: confirmedCount,
      canEdit: canEdit
    )
  }
}
