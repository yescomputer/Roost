public import Foundation
import Observation
import RoostApplication
import RoostDiagnostics
public import RoostDomain
import RoostIdentity
import RoostMedia
import RoostText

/// Edits one draft. Saving carries the revision the editor started from, so a newer save made
/// elsewhere is reported as a conflict and the text on screen is kept. Attachments are copied
/// into the account's attachment directory before they join the draft. Posting saves the draft
/// first and sends it through the account's publish coordinator; only a post X confirmed removes
/// the draft. HEIF/HEIC photos are prepared as JPEG; unsupported attachments stay drafts.

public nonisolated enum ComposerPollRequirement: Equatable, Sendable {
  case needsText
  case emptyChoice

  /// Returns the highest-priority requirement blocking a poll from posting so the section header
  /// explains why Post is disabled without stacking two notices on the first screen.
  public static func primary(text: String, poll: DraftPoll) -> Self? {
    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return .needsText
    }
    if !poll.isImagePoll,
      poll.choices.contains(where: {
        $0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      })
    {
      return .emptyChoice
    }
    return nil
  }
}

public nonisolated enum ComposerPollFocusPolicy {
  /// Keeps keyboard focus on an adjacent choice when removing the currently focused choice;
  /// removing an unfocused choice leaves focus unchanged.
  public static func nextFocusedChoiceAfterRemoval(
    removingID: UUID,
    focusedID: UUID?,
    choiceIDs: [UUID]
  ) -> UUID? {
    guard focusedID == removingID else { return focusedID }
    guard let index = choiceIDs.firstIndex(of: removingID) else { return nil }
    var remaining = choiceIDs
    remaining.remove(at: index)
    guard !remaining.isEmpty else { return nil }
    return remaining[min(index, remaining.count - 1)]
  }
}

extension ComposerModel {
  public var canSave: Bool {
    !mediaIntentLocked && !editingMedia && !handedOffToThread && saveState != .saving
      && !checkingPublication
      && !importing
      && !selectingAttachments
      && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
        || poll != nil || isThreadItem || videoSource != nil)
  }

  public var canSwitchDrafts: Bool {
    !isThreadItem && !handedOffToThread && !sendDelay.locksEditing && !mediaIntentLocked
      && !editingMedia
      && saveState != .saving && !checkingPublication && !importing && !selectingAttachments
      && postState != .posting && publication?.phase.isRunning != true
  }
  var emptyNewDraft: Bool {
    draft.revision == nil && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && attachments.isEmpty && videoSource == nil
      && poll?.choices.contains(where: {
        !$0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || $0.image != nil
      }) != true
  }
  public var needsCloseConfirmation: Bool { !handedOffToThread && edited && !emptyNewDraft }
  var canLeaveForDraftSwitch: Bool { canSwitchDrafts && (!edited || emptyNewDraft) }

  func draftPicker(readRemote: (@Sendable () async throws -> [UnsentPost])? = nil)
    -> ComposerDraftPickerModel
  {
    ComposerDraftPickerModel(composer: self, drafts: drafts, readRemote: readRemote)
  }

  /// Called only after selecting a different draft, never on opening/cancelling the picker.
  func prepareForDraftSwitch() async -> Bool {
    guard canSwitchDrafts else { return false }
    if edited, !emptyNewDraft {
      guard await save(), !edited else { return false }
    }
    do {
      try await drafts.validateOwner(owner)
      try Task.checkCancellation()
      return canLeaveForDraftSwitch
    } catch { return false }
  }

  public var canAddAttachment: Bool {
    (!isCommunityDraft || mediaPolicy.maximumPhotoVideoAttachmentCount(for: target) > 0)
      && !mediaIntentLocked && !editingMedia && !handedOffToThread && postState != .posting
      && saveState != .saving
      && !checkingPublication
      && !importing
      && !selectingAttachments
      && attachments.count < Self.maximumAttachments && poll == nil
  }

  public var canEditPoll: Bool {
    !mediaIntentLocked && !editingMedia && !handedOffToThread && !isThreadItem
      && postState != .posting
      && saveState != .saving
      && !checkingPublication
      && !importing
      && !selectingAttachments
  }

  public var canAddPoll: Bool {
    canEditPoll && target == .newPost && attachments.isEmpty && poll == nil
      && options.isDefault
  }

  public var canAddPollChoice: Bool {
    canEditPoll && (2..<4).contains(poll?.choices.count ?? 0)
  }

  public var canRemovePollChoice: Bool {
    canEditPoll && (poll?.choices.count ?? 0) > 2
  }

  public var hasUnsupportedPoll: Bool {
    guard let poll else { return false }
    return target != .newPost || !attachments.isEmpty
      || Set(poll.choices.map(\.id)).count != poll.choices.count
      || !PollCardInput(labels: poll.choices.map(\.label), durationMinutes: poll.durationMinutes)
        .isSupported
      || (poll.isImagePoll
        && poll.choices.contains { choice in
          guard let image = choice.image else { return true }
          return !["image/png", "image/jpeg", "image/heic", "image/heif"].contains(
            image.contentType ?? "")
        })
  }

  public func usePollImages() {
    guard canEditPoll, target == .newPost, attachments.isEmpty, poll != nil,
      poll?.imageIntent != true
    else { return }
    poll?.imageIntent = true
    edited = true
  }

  /// Only this explicit action converts image intent back to a text poll.
  public func useTextOnlyPoll() {
    guard canEditPoll, let current = poll, current.isImagePoll else { return }
    for image in current.choices.compactMap(\.image) { removeUnsavedCopy(image) }
    for index in current.choices.indices { poll?.choices[index].image = nil }
    poll?.imageIntent = nil
    edited = true
  }

  public func canSelectPollChoiceImage(_ id: UUID) -> Bool {
    canEditPoll && target == .newPost && attachments.isEmpty
      && poll?.isImagePoll == true && poll?.choices.contains { $0.id == id } == true
  }

  @discardableResult
  public func beginPollChoiceImageSelection(_ id: UUID) -> Bool {
    guard canSelectPollChoiceImage(id) else { return false }
    selectingAttachments = true
    importFailure = nil
    return true
  }

  public func removePollChoiceImage(_ id: UUID) {
    guard canEditPoll, let index = poll?.choices.firstIndex(where: { $0.id == id }),
      let image = poll?.choices[index].image
    else { return }
    poll?.choices[index].image = nil
    poll?.imageIntent = true
    removeUnsavedCopy(image)
    edited = true
  }

  public func addPoll() {
    guard canAddPoll else { return }
    poll = DraftPoll(
      choices: [.init(label: ""), .init(label: "")], durationMinutes: PollDuration.defaultMinutes)
    edited = true
  }

  public var pollDuration: PollDuration? {
    poll.flatMap { PollDuration(totalMinutes: $0.durationMinutes) }
  }

  public func setPollDuration(_ component: PollDuration.Component, to value: Int) {
    guard let next = pollDuration?.replacing(component, with: value) else { return }
    setPollDuration(totalMinutes: next.totalMinutes)
  }

  public func setPollDuration(totalMinutes: Int) {
    guard canEditPoll, poll != nil, PollDuration(totalMinutes: totalMinutes) != nil,
      poll?.durationMinutes != totalMinutes
    else { return }
    poll?.durationMinutes = totalMinutes
    edited = true
  }

  public func setPollChoice(_ text: String, for id: UUID) {
    guard canEditPoll, let index = poll?.choices.firstIndex(where: { $0.id == id }),
      poll?.choices[index].label != text
    else { return }
    poll?.choices[index].label = text
    edited = true
  }

  @discardableResult
  public func addPollChoice() -> UUID? {
    guard canAddPollChoice else { return nil }
    let choice = DraftPoll.Choice(label: "")
    poll?.choices.append(choice)
    edited = true
    return choice.id
  }

  public func removePollChoice(_ id: UUID) {
    guard canRemovePollChoice, let index = poll?.choices.firstIndex(where: { $0.id == id }) else {
      return
    }
    if let image = poll?.choices[index].image { removeUnsavedCopy(image) }
    poll?.choices.remove(at: index)
    edited = true
  }

  public func removePoll() {
    guard canEditPoll, poll != nil else { return }
    for image in poll?.choices.compactMap(\.image) ?? [] { removeUnsavedCopy(image) }
    poll = nil
    edited = true
  }

  @discardableResult
  public func save() async -> Bool {
    guard canSave else { return false }
    saveState = .saving
    var next = draft
    next.target = target
    next.text = text
    next.attachments = attachments
    next.poll = poll
    next.options = options
    next.videoSource = videoSource
    next.updatedAt = Date()
    let submitted = (text, attachments, poll, target, options, videoSource)
    do {
      let saved: Draft
      if let saveDraft {
        saved = try await saveDraft(next)
      } else {
        saved = try await drafts.save(next, owner: owner)
      }
      // Linked saves let the group store check all references and reclaim copies in the
      // shared persistence actor. A child editor must not delete another draft's shared file.
      if !isThreadItem {
        for image in draft.allAttachments
        where !saved.allAttachments.contains(where: {
          $0.id == image.id && $0.relativePath == image.relativePath
        }) {
          invalidateAttachmentURL(for: image)
          try? store.remove(image, owner: owner.id)
        }
      }
      draft = saved
      // Edits made while saving stay marked as unsaved, and callers must not dismiss as clean.
      edited =
        submitted.0 != text || submitted.1 != attachments || submitted.2 != poll
        || submitted.3 != target || submitted.4 != options || submitted.5 != videoSource
      saveState = .saved
      return !edited
    } catch DraftError.changed {
      saveState = .conflict
    } catch {
      saveState = .failed
    }
    return false
  }

  /// Locks saving, posting and other pickers while the native picker owns selection.
  @discardableResult
  public func beginAttachmentSelection() -> Bool {
    guard canAddAttachment else { return false }
    selectingAttachments = true
    importFailure = nil
    return true
  }

  public func endAttachmentSelection() { selectingAttachments = false }

  /// Files providers retain ownership of their originals; only account-owned copies join drafts.
  public func addAttachments(_ sources: [ComposerPickedAttachment]) async {
    await importAttachments(count: sources.count, loading: { sources[$0] }, removeSource: false)
  }

  /// Provider loading and copies run side by side; the items that import are kept and a
  /// failed one is reported.
  public func addPickedAttachments(
    count: Int, loading: @escaping @Sendable (Int) async throws -> ComposerPickedAttachment?
  ) async {
    await importAttachments(count: count, loading: loading, removeSource: true)
  }

  public func reportAttachmentSelectionFailure() {
    selectingAttachments = false
    importFailure = .unavailable
  }

  public func cancelAttachmentImport() {
    importTicket = UUID()
    attachmentCopy?.cancel()
    attachmentCopy = nil
    attachmentBatch?.cancel()
    attachmentBatch = nil
    importing = false
    selectingAttachments = false
    importFailure = nil
  }

  public func addPollChoiceImage(from file: URL, contentType: String?, for id: UUID) async {
    await importPollChoiceImage(
      for: id, loading: { ComposerPickedAttachment(url: file, contentType: contentType) },
      removeSource: false)
  }

  public func addPickedPollChoiceImage(
    for id: UUID, loading: @Sendable () async throws -> ComposerPickedAttachment?
  ) async {
    await importPollChoiceImage(for: id, loading: loading, removeSource: true)
  }

  func importPollChoiceImage(
    for id: UUID, loading: @Sendable () async throws -> ComposerPickedAttachment?,
    removeSource: Bool
  ) async {
    guard canSelectPollChoiceImage(id) else { return }
    let ticket = UUID()
    importTicket = ticket
    importing = true
    importFailure = nil
    var result: DraftAttachment?
    var accepted = false
    let store = self.store
    let accountID = owner.id
    defer {
      if !accepted, let result { try? store.remove(result, owner: accountID) }
      if importTicket == ticket {
        importing = false
        attachmentCopy = nil
      }
    }
    do {
      try await drafts.validateOwner(owner)
      guard importTicket == ticket, !Task.isCancelled else { return }
      guard let source = try await loading() else { throw AttachmentError.sourceUnavailable }
      defer { if removeSource { try? FileManager.default.removeItem(at: source.url) } }
      guard importTicket == ticket, !Task.isCancelled else { return }
      try await drafts.validateOwner(owner)
      guard importTicket == ticket, !Task.isCancelled else { return }
      let owner = self.owner
      let copy = Task {
        try await MediaBackgroundWork.run {
          // Metadata decides whether the image can be a choice; its PNG is made on publishing.
          try ChoiceImageUploadPreparation.validateSource(
            source.url, mediaType: source.contentType)
          let image =
            removeSource
            ? try store.importFile(
              movingFrom: source.url, owner: owner, contentType: source.contentType)
            : try store.importFile(from: source.url, owner: owner, contentType: source.contentType)
          do { try Task.checkCancellation() } catch {
            try? store.remove(image, owner: accountID)
            throw error
          }
          return image
        }
      }
      attachmentCopy = copy
      result = try await withTaskCancellationHandler {
        try await copy.value
      } onCancel: {
        copy.cancel()
      }
      try await drafts.validateOwner(owner)
      guard importTicket == ticket, !Task.isCancelled, poll?.isImagePoll == true,
        let index = poll?.choices.firstIndex(where: { $0.id == id }), let result
      else { return }
      if let old = poll?.choices[index].image { removeUnsavedCopy(old) }
      poll?.choices[index].image = result
      poll?.imageIntent = true
      edited = true
      accepted = true
    } catch {
      guard importTicket == ticket, !Task.isCancelled, !(error is CancellationError),
        (error as? DraftError) != .superseded
      else { return }
      importFailure = .choiceImage
    }
  }

  func removeUnsavedCopy(_ image: DraftAttachment) {
    invalidateAttachmentURL(for: image)
    guard !handedOffToThread else { return }
    if !draft.allAttachments.contains(where: {
      $0.id == image.id && $0.relativePath == image.relativePath
    }) {
      try? store.remove(image, owner: owner.id)
    }
  }

  func importAttachments(
    count: Int, loading: @escaping @Sendable (Int) async throws -> ComposerPickedAttachment?,
    removeSource: Bool
  ) async {
    guard count > 0, canAddAttachment else { return }
    guard count <= Self.maximumAttachments - attachments.count else {
      importFailure = .capacity
      return
    }
    let ticket = UUID()
    importTicket = ticket
    importing = true
    importFailure = nil
    var results: [DraftAttachment] = []
    var accepted = false
    let store = self.store
    let ownerRef = owner
    let accountID = owner.id
    defer {
      if !accepted {
        for result in results { try? store.remove(result, owner: accountID) }
      }
      if importTicket == ticket {
        importing = false
        attachmentBatch = nil
      }
    }
    do {
      // The account is checked once before the items load and once before they join.
      try await drafts.validateOwner(owner)
      guard importTicket == ticket, !Task.isCancelled else { return }
      // Items load and import side by side; each succeeds or fails on its own.
      let batch = Task {
        await withTaskGroup(of: (Int, DraftAttachment?).self) { group in
          for index in 0..<count {
            group.addTask {
              let result = await Self.importOne(
                index, loading: loading, store: store, owner: ownerRef, moving: removeSource)
              return (index, result)
            }
          }
          var imported = [DraftAttachment?](repeating: nil, count: count)
          for await (index, result) in group { imported[index] = result }
          return imported
        }
      }
      attachmentBatch = batch
      let imported = await withTaskCancellationHandler {
        await batch.value
      } onCancel: {
        batch.cancel()
      }
      results = imported.compactMap(\.self)
      guard importTicket == ticket, !Task.isCancelled else { return }
      try await drafts.validateOwner(owner)
      guard importTicket == ticket, !Task.isCancelled, !handedOffToThread else { return }
      // What imported stays, even when another item of the same pick failed.
      attachments.append(contentsOf: results)
      if !results.isEmpty { edited = true }
      accepted = true
      if results.count < count { importFailure = .unavailable }
    } catch {
      guard importTicket == ticket, !Task.isCancelled, !(error is CancellationError),
        (error as? DraftError) != .superseded
      else { return }
      importFailure = .unavailable
    }
  }

  /// Loads and imports one picked item; an owned temporary file is moved, not copied.
  nonisolated private static func importOne(
    _ index: Int, loading: @Sendable (Int) async throws -> ComposerPickedAttachment?,
    store: any AttachmentStoring, owner: AccountRef, moving: Bool
  ) async -> DraftAttachment? {
    guard let source = try? await loading(index) else { return nil }
    defer { if moving { try? FileManager.default.removeItem(at: source.url) } }
    guard !Task.isCancelled else { return nil }
    let url = source.url
    let type = source.contentType
    let result = try? await MediaBackgroundWork.run {
      moving
        ? try store.importFile(movingFrom: url, owner: owner, contentType: type)
        : try store.importFile(from: url, owner: owner, contentType: type)
    }
    if Task.isCancelled, let result {
      try? store.remove(result, owner: owner.id)
      return nil
    }
    return result
  }

  public func removeAttachment(_ id: UUID) {
    guard !mediaIntentLocked, !editingMedia, !handedOffToThread, postState != .posting,
      saveState != .saving,
      !importing, !selectingAttachments,
      let attachment = attachments.first(where: { $0.id == id })
    else { return }
    attachments.removeAll { $0.id == id }
    invalidateAttachmentURL(for: attachment)
    edited = true
    // A saved draft may still reference the file until the next save, so only unsaved copies
    // are deleted right away.
    if !draft.attachments.contains(where: { $0.id == id }) {
      try? store.remove(attachment, owner: owner.id)
    }
  }

  public func setAltText(_ text: String, for id: UUID) {
    guard !mediaIntentLocked, !editingMedia, !handedOffToThread, postState != .posting,
      let index = attachments.firstIndex(where: { $0.id == id }),
      PhotoAltText.supports(attachments[index].contentType)
    else { return }
    let next = text.isEmpty ? nil : text
    guard attachments[index].altText != next else { return }
    attachments[index].altText = next
    edited = true
  }

  public func canMoveAttachment(_ id: UUID, by offset: Int) -> Bool {
    guard !mediaIntentLocked, !editingMedia, !handedOffToThread, postState != .posting, !importing,
      !selectingAttachments,
      !checkingPublication, saveState != .saving, offset == 1 || offset == -1,
      let index = attachments.firstIndex(where: { $0.id == id })
    else { return false }
    return attachments.indices.contains(index + offset)
  }

  public func moveAttachment(_ id: UUID, by offset: Int) {
    guard canMoveAttachment(id, by: offset),
      let index = attachments.firstIndex(where: { $0.id == id })
    else { return }
    attachments.swapAt(index, index + offset)
    edited = true
  }

  public func canEditAttachment(_ id: UUID) -> Bool {
    !mediaIntentLocked && !editingMedia && !handedOffToThread && postState != .posting
      && postState != .failed(.publishing) && !checkingPublication && saveState != .saving
      && !importing && !selectingAttachments
      && attachments.contains {
        $0.id == id
          && [
            "image/png", "image/jpeg", "image/heic", "image/heif", "video/mp4", "video/quicktime",
          ].contains($0.contentType ?? "")
      }
  }

  public func beginMediaEdit(_ id: UUID) -> ComposerMediaEditRequest? {
    guard canEditAttachment(id), let attachment = attachments.first(where: { $0.id == id }),
      let file = url(for: attachment)
    else { return nil }
    let request = ComposerMediaEditRequest(id: UUID(), attachment: attachment, file: file)
    mediaEditRequest = request
    editingMedia = true
    mediaEditFailed = false
    return request
  }

  public func cancelMediaEdit(_ id: UUID? = nil) {
    guard id == nil || mediaEditRequest?.id == id else { return }
    mediaEditRequest = nil
    editingMedia = false
    mediaEditInspection?.cancel()
    mediaEditInspection = nil
    mediaEditPreparation?.cancel()
    mediaEditPreparation = nil
  }

  func ownsMediaEdit(_ request: ComposerMediaEditRequest) -> Bool {
    mediaEditRequest == request && editingMedia && attachments.contains(request.attachment)
      && !Task.isCancelled && !mediaIntentLocked && postState != .posting
  }

  public func inspectMediaEdit(_ request: ComposerMediaEditRequest) async
    -> ComposerMediaEditSource?
  {
    guard ownsMediaEdit(request) else { return nil }
    do {
      try await drafts.validateOwner(owner)
      guard ownsMediaEdit(request) else { return nil }
      let task = Task {
        try await MediaBackgroundWork.runAsync {
          if request.attachment.contentType?.hasPrefix("video/") == true {
            return ComposerMediaEditSource.video(
              try await VideoUploadPreparation.inspectForEditing(request.file))
          }
          return ComposerMediaEditSource.photo(
            try PhotoUploadPreparation.inspectForEditing(
              request.file, mediaType: request.attachment.contentType ?? ""))
        }
      }
      mediaEditInspection = task
      let result = try await withTaskCancellationHandler {
        try await task.value
      } onCancel: {
        task.cancel()
      }
      try await drafts.validateOwner(owner)
      guard ownsMediaEdit(request) else { return nil }
      mediaEditInspection = nil
      return result
    } catch {
      if ownsMediaEdit(request) { mediaEditFailed = true }
      return nil
    }
  }

  /// Checks the parameters against the original's metadata before accepting them; the one
  /// export happens on publishing, from the retained original and its checked source hash.
  @discardableResult public func applyMediaEdit(
    _ edit: DraftMediaEdit, request: ComposerMediaEditRequest
  ) async -> Bool {
    guard ownsMediaEdit(request), edit.isValid(for: request.attachment.contentType) else {
      return false
    }
    do {
      try await drafts.validateOwner(owner)
      guard ownsMediaEdit(request) else { return false }
      let task = Task {
        try await MediaBackgroundWork.validateMediaEdit(
          file: request.file, contentType: request.attachment.contentType, edit: edit)
      }
      mediaEditPreparation = task
      try await withTaskCancellationHandler {
        try await task.value
      } onCancel: {
        task.cancel()
      }
      try await drafts.validateOwner(owner)
      guard ownsMediaEdit(request),
        let index = attachments.firstIndex(where: { $0.id == request.attachment.id })
      else { return false }
      attachments[index].edit = edit
      attachments[index].upload = nil
      edited = true
      cancelMediaEdit(request.id)
      return true
    } catch {
      if ownsMediaEdit(request) { mediaEditFailed = true }
      return false
    }
  }

  public func restoreOriginalAttachment(_ id: UUID) async {
    guard canEditAttachment(id), let captured = attachments.first(where: { $0.id == id }),
      captured.edit != nil
    else { return }
    do {
      try await drafts.validateOwner(owner)
      guard canEditAttachment(id), let index = attachments.firstIndex(where: { $0 == captured })
      else { return }
      attachments[index].edit = nil
      attachments[index].upload = nil
      edited = true
      mediaEditFailed = false
    } catch { mediaEditFailed = true }
  }

  func retainProgress(_ saved: Draft) {
    draft = saved
    for index in attachments.indices {
      if let completed = saved.attachments.first(where: {
        $0.id == attachments[index].id && $0.relativePath == attachments[index].relativePath
          && $0.edit == attachments[index].edit
      }) {
        attachments[index].upload = completed.upload
      }
    }
    for index in poll?.choices.indices ?? 0..<0 {
      if let image = poll?.choices[index].image,
        let completed = saved.allAttachments.first(where: {
          $0.id == image.id && $0.relativePath == image.relativePath
        })
      {
        poll?.choices[index].image?.upload = completed.upload
      }
    }
  }

  func invalidateAttachmentURL(for attachment: DraftAttachment) {
    attachmentURLCache.removeValue(
      forKey: AttachmentURLKey(
        id: attachment.id, relativePath: attachment.relativePath, byteCount: attachment.byteCount))
  }

  public func url(for attachment: DraftAttachment) -> URL? {
    let key = AttachmentURLKey(
      id: attachment.id, relativePath: attachment.relativePath, byteCount: attachment.byteCount)
    if let cached = attachmentURLCache[key] { return cached }
    guard let resolved = try? store.url(for: attachment, owner: owner.id) else { return nil }
    attachmentURLCache[key] = resolved
    return resolved
  }

  /// Leaves without saving: attachment copies added since the last save are deleted and the
  /// editor returns to the saved draft.
  public func abandonChanges() {
    guard postState != .posting, !handedOffToThread else { return }
    cancelAttachmentImport()
    cancelMediaEdit()
    for attachment in attachments + (poll?.choices.compactMap(\.image) ?? []) {
      removeUnsavedCopy(attachment)
    }
    attachmentURLCache.removeAll()
    editableText = draft.text
    editableTarget = draft.target
    communityContext = nil
    attachments = draft.attachments
    poll = draft.poll
    videoSource = draft.videoSource
    options = draft.options
    // A schedule is never saved with a local draft, so abandoning drops it too.
    scheduleDate = nil
    edited = false
  }

  /// Deletes the draft (if it was saved) and every attachment file it or the editor holds.
  public func discard() async {
    guard postState != .posting, !handedOffToThread else { return }
    cancelAttachmentImport()
    cancelMediaEdit()
    // Only files no other draft still references are removed: the store decides that.
    var files = attachments + (poll?.choices.compactMap(\.image) ?? [])
    if let revision = draft.revision {
      do {
        let stored = try await drafts.delete(draft.id, revision: revision, owner: owner)
        files += stored
      } catch {
        saveState = .failed
        return
      }
    }
    attachmentURLCache.removeAll()
    attachments = []
    poll = nil
    videoSource = nil
    edited = false
    await ComposerAttachmentIO.removeFiles(files, owner: owner.id, from: store)
  }
}
