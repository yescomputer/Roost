import CoreGraphics
import Foundation
import Observation
import RoostDomain
import RoostIdentity
import RoostMedia
import UniformTypeIdentifiers

#if canImport(UIKit)
  import CoreTransferable
  import PhotosUI
  import SwiftUI
  import UIKit
#endif

/// Off-main-actor selection, journaled staging, preparation, and cleanup for `ListBannerEditor`.
nonisolated enum ListBannerEditorWork {
  nonisolated struct PickedPhotoPayload: Sendable {
    let bytes: Data
    let fileExtension: String
  }

  nonisolated struct StagedFile: Sendable {
    let id: UUID
    let file: URL
    let mediaType: String
  }

  nonisolated enum StagedFileOutcome: Sendable {
    case staged(StagedFile)
    case failed(cleanupFailed: Bool)
    case cancelled(cleanupFailed: Bool)
  }

  nonisolated struct StagedBanner: Sendable {
    let id: UUID
    let file: URL
    let mediaType: String
    let preview: PhotoEditSource
  }

  nonisolated enum StageOutcome: Sendable {
    case ready(StagedBanner)
    case failed(cleanupFailed: Bool)
    case cancelled(cleanupFailed: Bool)
  }

  /// Reads a `PhotosPicker` image into memory off the main actor without creating an untracked
  /// disk copy before the banner file journal records a durable pending entry.
  @concurrent static func readPickedPhoto(_ receivedFile: URL) async throws -> PickedPhotoPayload {
    try Task.checkCancellation()
    let attributes = try receivedFile.resourceValues(forKeys: [
      .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
    ])
    guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
      let size = attributes.fileSize,
      (1...PhotoUploadPreparation.maximumSourceBytes).contains(size)
    else { throw PhotoPreparationError.unreadableImage }
    // The provider owns its URL. No untracked selection copy is created here.
    let bytes = try Data(contentsOf: receivedFile)
    try Task.checkCancellation()
    guard !bytes.isEmpty, bytes.count <= PhotoUploadPreparation.maximumSourceBytes else {
      throw PhotoPreparationError.unreadableImage
    }
    return PickedPhotoPayload(bytes: bytes, fileExtension: receivedFile.pathExtension)
  }

  /// Validates and copies `original` into a journaled banner directory off the main actor.
  /// Security-scoped access spans metadata checks and copying. Any claimed work ID is discarded
  /// immediately on failure or cancellation without skipping cleanup for cancellation.
  @concurrent static func stageFile(
    original: URL, securityScoped: Bool, owner: AccountRef, files: any ListBannerFileStoring
  ) async -> StagedFileOutcome {
    var claimed: UUID?
    do {
      try Task.checkCancellation()
      let access = securityScoped && original.startAccessingSecurityScopedResource()
      defer { if access { original.stopAccessingSecurityScopedResource() } }
      try Task.checkCancellation()
      let attributes = try original.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
      guard attributes.isRegularFile == true, let size = attributes.fileSize,
        (1...PhotoUploadPreparation.maximumSourceBytes).contains(size),
        let type = UTType(filenameExtension: original.pathExtension)?.preferredMIMEType,
        ["image/png", "image/jpeg", "image/heic", "image/heif"].contains(type)
      else { throw PhotoPreparationError.unreadableImage }
      let id = try files.begin(owner: owner)
      claimed = id
      let selected = try files.withDirectory(id, owner: owner) { directory in
        let file = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(
          original.pathExtension)
        try FileManager.default.copyItem(at: original, to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return file
      }
      try Task.checkCancellation()
      return .staged(StagedFile(id: id, file: selected, mediaType: type))
    } catch {
      return finishFailedStagedFile(claimed: claimed, error: error, owner: owner, files: files)
    }
  }

  /// Validates and writes in-memory image bytes into a journaled banner directory off the main
  /// actor so callers can release picker bytes before preview decoding begins.
  @concurrent static func stageBytes(
    _ bytes: Data, fileExtension: String, owner: AccountRef, files: any ListBannerFileStoring
  ) async -> StagedFileOutcome {
    var claimed: UUID?
    do {
      try Task.checkCancellation()
      guard !bytes.isEmpty, bytes.count <= PhotoUploadPreparation.maximumSourceBytes,
        let type = UTType(filenameExtension: fileExtension)?.preferredMIMEType,
        ["image/png", "image/jpeg", "image/heic", "image/heif"].contains(type)
      else { throw PhotoPreparationError.unreadableImage }
      let id = try files.begin(owner: owner)
      claimed = id
      let selected = try files.withDirectory(id, owner: owner) { directory in
        let file = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(
          fileExtension)
        try bytes.write(to: file, options: [.withoutOverwriting, .completeFileProtection])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return file
      }
      try Task.checkCancellation()
      return .staged(StagedFile(id: id, file: selected, mediaType: type))
    } catch {
      return finishFailedStagedFile(claimed: claimed, error: error, owner: owner, files: files)
    }
  }

  /// Decodes the editing preview inside the journaled directory off the main actor, discarding
  /// the work ID on failure or cancellation without skipping cleanup for cancellation.
  @concurrent static func inspectStaged(
    _ staged: StagedFile, owner: AccountRef, files: any ListBannerFileStoring
  ) async -> StageOutcome {
    do {
      try Task.checkCancellation()
      let preview = try files.withDirectory(staged.id, owner: owner) { _ in
        try PhotoUploadPreparation.inspectForEditing(staged.file, mediaType: staged.mediaType)
      }
      try Task.checkCancellation()
      return .ready(
        StagedBanner(
          id: staged.id, file: staged.file, mediaType: staged.mediaType, preview: preview))
    } catch {
      let cleanupFailed = !discardSync(staged.id, owner: owner, files: files)
      if error is CancellationError || Task.isCancelled {
        return .cancelled(cleanupFailed: cleanupFailed)
      }
      return .failed(cleanupFailed: cleanupFailed)
    }
  }

  /// Crops and encodes the prepared banner PNG inside the journaled directory off the main actor.
  @concurrent static func prepare(
    file: URL, mediaType: String, source: PhotoEditSource,
    crop: MediaPhotoCrop, id: UUID, owner: AccountRef,
    files: any ListBannerFileStoring
  ) async throws -> URL {
    try Task.checkCancellation()
    return try files.withDirectory(id, owner: owner) { directory in
      try Task.checkCancellation()
      let prepared = try ListBannerPreparation.prepare(
        file, mediaType: mediaType, source: source,
        crop: crop, directory: directory)
      do {
        try Task.checkCancellation()
        return prepared
      } catch {
        try? FileManager.default.removeItem(at: prepared)
        throw error
      }
    }
  }

  /// Discards a journaled banner work ID off the main actor. Never skips cleanup if cancelled.
  @concurrent static func discard(
    _ id: UUID, owner: AccountRef, files: any ListBannerFileStoring
  ) async -> Bool {
    discardSync(id, owner: owner, files: files)
  }

  private static func finishFailedStagedFile(
    claimed: UUID?, error: any Error, owner: AccountRef, files: any ListBannerFileStoring
  ) -> StagedFileOutcome {
    let cleanupFailed = claimed.map { !discardSync($0, owner: owner, files: files) } ?? false
    if error is CancellationError || Task.isCancelled {
      return .cancelled(cleanupFailed: cleanupFailed)
    }
    return .failed(cleanupFailed: cleanupFailed)
  }

  private static func discardSync(
    _ id: UUID, owner: AccountRef, files: any ListBannerFileStoring
  ) -> Bool {
    do {
      try files.discard(id, owner: owner)
      return true
    } catch {
      return false
    }
  }
}

/// Main-actor state and structured off-main-actor journal lifecycle for `ListBannerEditor`.
@MainActor @Observable final class ListBannerEditorSession {
  private struct TrackedWork {
    let owner: AccountRef
    let files: any ListBannerFileStoring
    let onCleanupFailure: @MainActor () -> Void
  }

  var source: PhotoEditSource?
  var file: URL?
  var mediaType: String?
  var selection = CGRect(x: 0, y: 0, width: 1, height: 1)
  var preparing = false
  var saving = false
  var failed = false
  var cleanupFailed = false
  @ObservationIgnored private var fileWorkID: UUID?
  @ObservationIgnored private var trackedWork: [UUID: TrackedWork] = [:]
  @ObservationIgnored private var generation: UInt64 = 0
  @ObservationIgnored private var isClosed = false
  @ObservationIgnored private var currentWork: Task<Void, Never>?
  @ObservationIgnored private var activeWork: [UInt64: Task<Void, Never>] = [:]
  @ObservationIgnored private var activeHandoff: Task<Void, Never>?
  @ObservationIgnored private var activeCleanups: [UInt64: Task<Void, Never>] = [:]
  @ObservationIgnored private var cleanupSequence: UInt64 = 0
  @ObservationIgnored private var closeTask: Task<Void, Never>?

  init() {}

  var crop: MediaPhotoCrop? {
    guard let source else { return nil }
    return MediaPhotoCrop(
      x: selection.minX, y: selection.minY, width: selection.width,
      height: selection.height, sourceWidth: source.width, sourceHeight: source.height,
      sourceOrientation: source.orientation)
  }

  @discardableResult
  func selectFile(
    _ original: URL, securityScoped: Bool, files: (any ListBannerFileStoring)?, owner: AccountRef,
    onCleanupFailure: @escaping @MainActor () -> Void
  ) -> Task<Void, Never>? {
    guard !saving else { return nil }
    guard let files else {
      failUnavailableFiles()
      return nil
    }
    return beginWork { [weak self] token in
      let stagedFile = await ListBannerEditorWork.stageFile(
        original: original, securityScoped: securityScoped, owner: owner, files: files)
      await Self.finishStagedFile(
        stagedFile, session: self, token: token, owner: owner, files: files,
        onCleanupFailure: onCleanupFailure)
    }
  }

  @discardableResult
  func selectBytes(
    _ bytes: Data, fileExtension: String, files: (any ListBannerFileStoring)?, owner: AccountRef,
    onCleanupFailure: @escaping @MainActor () -> Void
  ) -> Task<Void, Never>? {
    guard !saving else { return nil }
    guard let files else {
      failUnavailableFiles()
      return nil
    }
    return beginWork { [weak self] token in
      let stagedFile = await ListBannerEditorWork.stageBytes(
        bytes, fileExtension: fileExtension, owner: owner, files: files)
      await Self.finishStagedFile(
        stagedFile, session: self, token: token, owner: owner, files: files,
        onCleanupFailure: onCleanupFailure)
    }
  }

  @discardableResult
  func selectPickedPhoto(
    files: (any ListBannerFileStoring)?, owner: AccountRef,
    onCleanupFailure: @escaping @MainActor () -> Void,
    load: @escaping @MainActor () async throws -> ListBannerEditorWork.PickedPhotoPayload
  ) -> Task<Void, Never>? {
    guard !saving else { return nil }
    guard let files else {
      failUnavailableFiles()
      return nil
    }
    return beginWork { [weak self] token in
      let stagedFile: ListBannerEditorWork.StagedFileOutcome
      do {
        let payload = try await load()
        guard let self, !self.isClosed, self.generation == token, !Task.isCancelled else { return }
        stagedFile = await ListBannerEditorWork.stageBytes(
          payload.bytes, fileExtension: payload.fileExtension, owner: owner, files: files)
      } catch {
        guard let self, !self.isClosed, self.generation == token, !Task.isCancelled,
          !(error is CancellationError)
        else { return }
        self.failed = true
        return
      }
      // `payload` is out of scope before decoding starts so picker bytes are released promptly.
      await Self.finishStagedFile(
        stagedFile, session: self, token: token, owner: owner, files: files,
        onCleanupFailure: onCleanupFailure)
    }
  }

  @discardableResult
  func save(
    owner: AccountRef,
    handoff: @escaping @MainActor (URL) async -> Void
  ) -> Task<Void, Never>? {
    guard !isClosed, !preparing, !saving, let file, let mediaType, let source, let crop,
      let id = fileWorkID, let entry = trackedWork[id], entry.owner == owner
    else { return nil }
    let files = entry.files
    return beginWork { [weak self] token in
      do {
        let prepared = try await ListBannerEditorWork.prepare(
          file: file, mediaType: mediaType, source: source,
          crop: crop, id: id, owner: owner, files: files)
        guard let self, !self.isClosed, self.generation == token, !Task.isCancelled else { return }
        self.saving = true
        self.preparing = false
        self.currentWork = nil
        let handoffTask = Task { await handoff(prepared) }
        self.activeHandoff = handoffTask
        await handoffTask.value
        if self.activeHandoff == handoffTask {
          self.activeHandoff = nil
          self.saving = false
        }
      } catch {
        guard let self, !self.isClosed, self.generation == token, !Task.isCancelled,
          !(error is CancellationError)
        else { return }
        self.failed = true
      }
    }
  }

  @discardableResult
  func close() -> Task<Void, Never> {
    if let closeTask { return closeTask }
    isClosed = true
    generation &+= 1
    preparing = false
    currentWork?.cancel()
    currentWork = nil
    let pendingWork = Array(activeWork.values)
    for task in pendingWork { task.cancel() }
    let pendingHandoff = activeHandoff
    let pendingCleanups = Array(activeCleanups.values)
    let remaining = trackedWork
    trackedWork.removeAll()
    let task = Task { [weak self] in
      for work in pendingWork { await work.value }
      if let pendingHandoff { await pendingHandoff.value }
      for cleanup in pendingCleanups { await cleanup.value }
      for (id, entry) in remaining {
        let discarded = await ListBannerEditorWork.discard(
          id, owner: entry.owner, files: entry.files)
        if !discarded {
          self?.cleanupFailed = true
          entry.onCleanupFailure()
        }
      }
    }
    closeTask = task
    return task
  }

  private func failUnavailableFiles() {
    guard !isClosed else { return }
    currentWork?.cancel()
    currentWork = nil
    generation &+= 1
    preparing = false
    failed = true
  }

  private func beginWork(
    _ body: @escaping @MainActor (UInt64) async -> Void
  ) -> Task<Void, Never>? {
    guard !isClosed else { return nil }
    currentWork?.cancel()
    generation &+= 1
    let token = generation
    preparing = true
    let task = Task { [weak self] in
      await body(token)
      guard let self else { return }
      self.activeWork.removeValue(forKey: token)
      if self.generation == token {
        self.preparing = false
        self.currentWork = nil
      }
    }
    currentWork = task
    activeWork[token] = task
    return task
  }

  private static func finishStagedFile(
    _ stagedFile: ListBannerEditorWork.StagedFileOutcome,
    session: ListBannerEditorSession?,
    token: UInt64,
    owner: AccountRef,
    files: any ListBannerFileStoring,
    onCleanupFailure: @escaping @MainActor () -> Void
  ) async {
    let staged: ListBannerEditorWork.StagedFile
    switch stagedFile {
    case .staged(let value):
      staged = value
    case .failed(let cleanupFailed):
      if cleanupFailed {
        session?.cleanupFailed = true
        onCleanupFailure()
      }
      if let session, !session.isClosed, session.generation == token, !Task.isCancelled {
        session.failed = true
      }
      return
    case .cancelled(let cleanupFailed):
      if cleanupFailed {
        session?.cleanupFailed = true
        onCleanupFailure()
      }
      return
    }

    guard let session, !session.isClosed, session.generation == token, !Task.isCancelled else {
      let discarded = await ListBannerEditorWork.discard(staged.id, owner: owner, files: files)
      if !discarded {
        session?.cleanupFailed = true
        onCleanupFailure()
      }
      return
    }

    let outcome = await ListBannerEditorWork.inspectStaged(staged, owner: owner, files: files)
    switch outcome {
    case .ready(let ready):
      guard !session.isClosed, session.generation == token, !Task.isCancelled else {
        let discarded = await ListBannerEditorWork.discard(ready.id, owner: owner, files: files)
        if !discarded {
          session.cleanupFailed = true
          onCleanupFailure()
        }
        return
      }
      session.install(ready, owner: owner, files: files, onCleanupFailure: onCleanupFailure)
    case .failed(let cleanupFailed):
      if cleanupFailed {
        session.cleanupFailed = true
        onCleanupFailure()
      }
      if !session.isClosed, session.generation == token, !Task.isCancelled {
        session.failed = true
      }
    case .cancelled(let cleanupFailed):
      if cleanupFailed {
        session.cleanupFailed = true
        onCleanupFailure()
      }
    }
  }

  private func install(
    _ staged: ListBannerEditorWork.StagedBanner, owner: AccountRef,
    files: any ListBannerFileStoring, onCleanupFailure: @escaping @MainActor () -> Void
  ) {
    trackedWork[staged.id] = TrackedWork(
      owner: owner, files: files, onCleanupFailure: onCleanupFailure)
    let previous = fileWorkID
    fileWorkID = staged.id
    source = staged.preview
    file = staged.file
    mediaType = staged.mediaType
    failed = false
    selection =
      PhotoCropGeometry(source: CGSize(width: staged.preview.width, height: staged.preview.height))
      .preset(.banner, within: CGRect(x: 0, y: 0, width: 1, height: 1)) ?? .zero
    if let previous { scheduleDiscard(previous) }
  }

  private func scheduleDiscard(_ id: UUID) {
    guard let entry = trackedWork.removeValue(forKey: id) else { return }
    cleanupSequence &+= 1
    let key = cleanupSequence
    let task = Task { [weak self] in
      let discarded = await ListBannerEditorWork.discard(
        id, owner: entry.owner, files: entry.files)
      if !discarded {
        self?.cleanupFailed = true
        if let self, !self.isClosed {
          self.trackedWork[id] = entry
        }
        entry.onCleanupFailure()
      }
      self?.activeCleanups.removeValue(forKey: key)
    }
    activeCleanups[key] = task
  }
}

#if canImport(UIKit)
  private nonisolated struct ListPickedPhoto: Transferable, Sendable {
    let payload: ListBannerEditorWork.PickedPhotoPayload
    static var transferRepresentation: some TransferRepresentation {
      FileRepresentation(importedContentType: .image) { received in
        ListPickedPhoto(payload: try await ListBannerEditorWork.readPickedPhoto(received.file))
      }
    }
  }

  /// Choosing and cropping stays local. Only this sheet's explicit Save uploads an image.
  struct ListBannerEditor: View {
    @Environment(\.dismiss) private var dismiss
    #if DEBUG
      @Environment(\.readingDiagnostics.syntheticListBannerPhoto) private var syntheticPhoto

      @ViewBuilder private var localTestPhotoButton: some View {
        if let syntheticPhoto {
          Button("Choose photo") {
            let model = model
            session.selectBytes(
              syntheticPhoto, fileExtension: "png", files: model.files, owner: owner,
              onCleanupFailure: { model.fileCleanupFailed = true })
          }.accessibilityIdentifier("list-banner-synthetic-photo")
        }
      }
    #else
      @ViewBuilder private var localTestPhotoButton: some View { EmptyView() }
    #endif
    let listID: String
    let owner: AccountRef
    let model: ListAppearanceModel
    @State private var picked: PhotosPickerItem?
    @State private var confirmingDiscard = false
    @State private var importing = false
    @State private var previews = DecodedPreviewImage()
    @State private var session = ListBannerEditorSession()

    var body: some View {
      NavigationStack {
        ReadingForm {
          Section {
            localTestPhotoButton
            PhotosPicker(selection: $picked, matching: .images, preferredItemEncoding: .current) {
              Label("Choose photo", systemImage: "photo")
            }.accessibilityIdentifier("list-banner-photo-library")
            Button("Choose file", systemImage: "folder") { importing = true }
              .accessibilityIdentifier("list-banner-photo-file")
          }.disabled(busy)
          if let source = session.source, let image = previews.image(for: source) {
            Section("Preview") {
              PhotoCropCanvas(
                image: image, sourceSize: CGSize(width: source.width, height: source.height),
                aspect: .banner, selection: $session.selection)
              Text("Drag the corners or edges to crop. Drag inside the frame to move it.")
                .font(.footnote).foregroundStyle(.secondary)
            }.disabled(busy)
          }
        }
        // An editor's status sits in a bar over the bottom edge, as the profile editor's does.
        .pageStatusBars(edge: .bottom) {
          VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
            if session.preparing { StatusRow(working: Text("Preparing edited media…")) }
            if session.failed {
              StatusRow(
                tone: .failure,
                Text("This photo could not be prepared. Choose a static photo and try again."))
            }
            ListBannerNotice(listID: listID, model: model)
            if session.cleanupFailed || model.fileCleanupFailed {
              StatusRow(tone: .failure, Text("Temporary banner files could not be removed."))
            }
          }
          .pageStatusBarLayout()
        }
        .navigationTitle(
          String(localized: "Edit list banner")
        )
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            // A chosen photo that was not saved asks before closing, as the profile photo does.
            ModalCloseButton {
              if session.crop != nil { confirmingDiscard = true } else { dismiss() }
            }.disabled(busy)
              .accessibilityIdentifier("list-banner-photo-cancel")
          }
          ToolbarItem(placement: .confirmationAction) {
            Button("Save", role: .confirm) { save() }
              .disabled(
                session.crop == nil || session.preparing || session.saving
                  || !model.canBanner(listID)
              )
              .accessibilityIdentifier("list-banner-photo-save")
          }
        }
        // The crop frame is dragged vertically too; a pull on it must not close the sheet.
        .interactiveDismissDisabled(busy || session.crop != nil)
        .alert("Discard changes?", isPresented: $confirmingDiscard) {
          Button("Discard changes", role: .destructive) { dismiss() }
          Button("Keep editing", role: .cancel) {}
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.png, .jpeg, .heic, .heif]) {
          result in
          switch result {
          case .success(let url):
            let model = model
            session.selectFile(
              url, securityScoped: true, files: model.files, owner: owner,
              onCleanupFailure: { model.fileCleanupFailed = true })
          case .failure(let error):
            if (error as NSError).code != NSUserCancelledError { session.failed = true }
          }
        }
        .onChange(of: picked) {
          guard let item = picked else { return }
          let model = model
          session.selectPickedPhoto(
            files: model.files, owner: owner,
            onCleanupFailure: { model.fileCleanupFailed = true },
            load: {
              guard let value = try await item.loadTransferable(type: ListPickedPhoto.self)
              else {
                throw PhotoPreparationError.unreadableImage
              }
              return value.payload
            })
        }
        .onChange(of: model.states[listID]?.bannerResult) {
          if case .confirmed = model.states[listID]?.bannerResult?.outcome { dismiss() }
        }
        .onDisappear { session.close() }
      }
    }
    private var busy: Bool { session.preparing || session.saving || model.busy.contains(listID) }
    private func save() {
      session.save(owner: owner) { prepared in
        await model.changeBanner(prepared, id: listID)
      }
    }
  }
#endif
