import CoreGraphics
import Foundation
import Observation
import RoostDomain
import RoostMedia
import UniformTypeIdentifiers

#if canImport(UIKit)
  import CoreTransferable
  import PhotosUI
  import SwiftUI
  import UIKit
#endif

/// Off-main-actor file staging, inspection, preparation, and cleanup for `ProfilePhotoEditor`.
nonisolated enum ProfilePhotoEditorWork {
  nonisolated struct StagedPhoto: Sendable {
    let file: URL
    let mediaType: String
    let preview: PhotoEditSource
  }

  /// Copies a `PhotosPicker` image off the main actor, enforcing size, regular-file, and `0o600`
  /// permission checks while deleting any partial copy on error or cancellation.
  @concurrent static func copyPickedPhoto(_ receivedFile: URL) async throws -> URL {
    try Task.checkCancellation()
    let attributes = try receivedFile.resourceValues(forKeys: [
      .isRegularFileKey, .fileSizeKey,
    ])
    guard attributes.isRegularFile == true, let size = attributes.fileSize,
      (1...PhotoUploadPreparation.maximumSourceBytes).contains(size)
    else { throw PhotoPreparationError.unreadableImage }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      .appendingPathExtension(receivedFile.pathExtension)
    do {
      try FileManager.default.copyItem(at: receivedFile, to: file)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
      try Task.checkCancellation()
    } catch {
      try? FileManager.default.removeItem(at: file)
      throw error
    }
    return file
  }

  /// Validates and copies `original` into `directory`, then inspects its preview off the main
  /// actor. Security-scoped access (when requested) spans metadata validation and copying, and a
  /// temporary picked source is always removed even on error or cancellation.
  @concurrent static func stageAndInspect(
    original: URL, directory: URL, securityScoped: Bool, removeSourceAfterCopy: Bool
  ) async throws -> StagedPhoto {
    defer {
      if removeSourceAfterCopy {
        try? FileManager.default.removeItem(at: original)
      }
    }
    try Task.checkCancellation()
    let (copy, type): (URL, String) = try {
      let access = securityScoped && original.startAccessingSecurityScopedResource()
      defer { if access { original.stopAccessingSecurityScopedResource() } }
      try Task.checkCancellation()
      let attributes = try original.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
      guard attributes.isRegularFile == true, let size = attributes.fileSize,
        (1...PhotoUploadPreparation.maximumSourceBytes).contains(size),
        let type = UTType(filenameExtension: original.pathExtension)?.preferredMIMEType,
        ["image/png", "image/jpeg", "image/heic", "image/heif"].contains(type)
      else { throw PhotoPreparationError.unreadableImage }
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      let copy = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(
        original.pathExtension)
      do {
        try FileManager.default.copyItem(at: original, to: copy)
        return (copy, type)
      } catch {
        try? FileManager.default.removeItem(at: copy)
        throw error
      }
    }()
    do {
      try Task.checkCancellation()
      let preview = try PhotoUploadPreparation.inspectForEditing(copy, mediaType: type)
      try Task.checkCancellation()
      return StagedPhoto(file: copy, mediaType: type, preview: preview)
    } catch {
      try? FileManager.default.removeItem(at: copy)
      throw error
    }
  }

  /// Crops and encodes the prepared PNG into `directory` off the main actor.
  @concurrent static func prepare(
    file: URL, mediaType: String, source: PhotoEditSource,
    crop: MediaPhotoCrop, directory: URL, slot: ProfileImageSlot
  ) async throws -> URL {
    try Task.checkCancellation()
    let prepared = try ProfilePhotoPreparation.prepare(
      file, mediaType: mediaType, source: source,
      crop: crop, directory: directory, slot: slot)
    do {
      try Task.checkCancellation()
      return prepared
    } catch {
      try? FileManager.default.removeItem(at: prepared)
      throw error
    }
  }

  /// Removes a temporary file or directory off the main actor. Never skips cleanup if cancelled.
  @concurrent static func removeItem(_ url: URL) async {
    try? FileManager.default.removeItem(at: url)
  }
}

/// Main-actor state and structured off-main-actor file lifecycle for `ProfilePhotoEditor`.
@MainActor @Observable final class ProfilePhotoEditorSession {
  var source: PhotoEditSource?
  var file: URL?
  var mediaType: String?
  /// The kept part of the photo in the upright source's unit square, at the slot's ratio.
  var selection = CGRect(x: 0, y: 0, width: 1, height: 1)
  /// The slot the editor crops for; a new photo starts with its largest centred crop.
  var slot = ProfileImageSlot.avatar
  var preparing = false
  var saving = false
  var failed = false
  @ObservationIgnored let directory: URL
  @ObservationIgnored private var generation: UInt64 = 0
  @ObservationIgnored private var isClosed = false
  @ObservationIgnored private var currentWork: Task<Void, Never>?
  @ObservationIgnored private var activeWork: [UInt64: Task<Void, Never>] = [:]
  @ObservationIgnored private var activeHandoff: Task<Void, Never>?
  @ObservationIgnored private var activeCleanups: [UInt64: Task<Void, Never>] = [:]
  @ObservationIgnored private var cleanupSequence: UInt64 = 0
  @ObservationIgnored private var closeTask: Task<Void, Never>?

  init(
    directory: URL = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString)
  ) {
    self.directory = directory
  }

  func crop(for slot: ProfileImageSlot) -> MediaPhotoCrop? {
    guard let source, selection.width > 0, selection.height > 0 else { return nil }
    return MediaPhotoCrop(
      x: selection.minX, y: selection.minY, width: selection.width,
      height: selection.height, sourceWidth: source.width, sourceHeight: source.height,
      sourceOrientation: source.orientation)
  }

  @discardableResult
  func selectFile(_ original: URL, securityScoped: Bool) -> Task<Void, Never>? {
    guard !saving else { return nil }
    let directory = self.directory
    return beginWork { [weak self] token in
      do {
        let staged = try await ProfilePhotoEditorWork.stageAndInspect(
          original: original, directory: directory,
          securityScoped: securityScoped, removeSourceAfterCopy: false)
        guard let self, !self.isClosed, self.generation == token, !Task.isCancelled else {
          await ProfilePhotoEditorWork.removeItem(staged.file)
          return
        }
        self.install(staged)
      } catch {
        guard let self, !self.isClosed, self.generation == token, !Task.isCancelled,
          !(error is CancellationError)
        else { return }
        self.failed = true
      }
    }
  }

  @discardableResult
  func selectPickedPhoto(
    load: @escaping @MainActor () async throws -> URL
  ) -> Task<Void, Never>? {
    guard !saving else { return nil }
    let directory = self.directory
    return beginWork { [weak self] token in
      do {
        let pickedFile = try await load()
        guard let self, !self.isClosed, self.generation == token, !Task.isCancelled else {
          await ProfilePhotoEditorWork.removeItem(pickedFile)
          return
        }
        let staged = try await ProfilePhotoEditorWork.stageAndInspect(
          original: pickedFile, directory: directory,
          securityScoped: false, removeSourceAfterCopy: true)
        guard !self.isClosed, self.generation == token, !Task.isCancelled else {
          await ProfilePhotoEditorWork.removeItem(staged.file)
          return
        }
        self.install(staged)
      } catch {
        guard let self, !self.isClosed, self.generation == token, !Task.isCancelled,
          !(error is CancellationError)
        else { return }
        self.failed = true
      }
    }
  }

  @discardableResult
  func save(
    slot: ProfileImageSlot,
    handoff: @escaping @MainActor (URL) async -> Void
  ) -> Task<Void, Never>? {
    guard !isClosed, !preparing, !saving, let file, let mediaType, let source,
      let crop = crop(for: slot)
    else { return nil }
    let directory = self.directory
    return beginWork { [weak self] token in
      do {
        let prepared = try await ProfilePhotoEditorWork.prepare(
          file: file, mediaType: mediaType, source: source,
          crop: crop, directory: directory, slot: slot)
        guard let self, !self.isClosed, self.generation == token, !Task.isCancelled else {
          await ProfilePhotoEditorWork.removeItem(prepared)
          return
        }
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
        if !self.isClosed {
          self.scheduleRemoval(prepared)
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
    let directory = self.directory
    let task = Task {
      for work in pendingWork { await work.value }
      if let pendingHandoff { await pendingHandoff.value }
      for cleanup in pendingCleanups { await cleanup.value }
      await ProfilePhotoEditorWork.removeItem(directory)
    }
    closeTask = task
    return task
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

  private func install(_ staged: ProfilePhotoEditorWork.StagedPhoto) {
    let previous = file
    source = staged.preview
    file = staged.file
    mediaType = staged.mediaType
    failed = false
    selection =
      PhotoCropGeometry(source: CGSize(width: staged.preview.width, height: staged.preview.height))
      .preset(
        slot == .avatar ? .square : .banner, within: CGRect(x: 0, y: 0, width: 1, height: 1))
      ?? .zero
    if let previous { scheduleRemoval(previous) }
  }

  private func scheduleRemoval(_ url: URL) {
    cleanupSequence &+= 1
    let key = cleanupSequence
    let task = Task { [weak self] in
      await ProfilePhotoEditorWork.removeItem(url)
      self?.activeCleanups.removeValue(forKey: key)
    }
    activeCleanups[key] = task
  }
}

#if canImport(UIKit)
  private nonisolated struct ProfilePickedPhoto: Transferable, Sendable {
    let file: URL
    static var transferRepresentation: some TransferRepresentation {
      FileRepresentation(importedContentType: .image) { received in
        ProfilePickedPhoto(file: try await ProfilePhotoEditorWork.copyPickedPhoto(received.file))
      }
    }
  }

  /// Choosing and cropping stays local. Only this sheet's explicit Save uploads an image.
  struct ProfilePhotoEditor: View {
    @Environment(\.dismiss) private var dismiss
    let model: ProfileEditorModel
    let slot: ProfileImageSlot
    @State private var picked: PhotosPickerItem?
    @State private var importing = false
    @State private var previews = DecodedPreviewImage()
    @State private var confirmingDiscard = false
    @State private var session = ProfilePhotoEditorSession()

    var body: some View {
      NavigationStack {
        Form {
          Section {
            PhotosPicker(selection: $picked, matching: .images, preferredItemEncoding: .current) {
              Label("Choose photo", systemImage: "photo")
            }.accessibilityIdentifier("profile-photo-library")
            Button("Choose file", systemImage: "folder") { importing = true }
              .accessibilityIdentifier("profile-photo-file")
          }.disabled(busy)
          if let source = session.source, let image = previews.image(for: source) {
            // The same direct crop as a list's banner; an avatar shows the circle it becomes.
            Section {
              PhotoCropCanvas(
                image: image, sourceSize: CGSize(width: source.width, height: source.height),
                aspect: slot == .avatar ? .square : .banner, selection: $session.selection,
                circular: slot == .avatar
              )
              .accessibilityIdentifier("profile-photo-preview")
              Text("Drag the corners or edges to crop. Drag inside the frame to move it.")
                .font(.footnote).foregroundStyle(.secondary)
            } header: {
              Text("Preview")
            } footer: {
              Text("Only the selected crop is uploaded. Image metadata is removed.")
            }
            .disabled(busy)
          }
        }
        // An editor's status sits in a bar over the bottom edge, as the profile editor's does.
        .pageStatusBars(edge: .bottom) {
          status
        }
        .navigationTitle(
          slot == .avatar ? String(localized: "Edit avatar") : String(localized: "Edit banner")
        )
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            // A chosen photo that was not saved asks before closing.
            ModalCloseButton {
              if crop != nil { confirmingDiscard = true } else { dismiss() }
            }.disabled(busy)
              .accessibilityIdentifier("profile-photo-cancel")
          }
          ToolbarItem(placement: .confirmationAction) {
            Button("Save", role: .confirm) { save() }
              .disabled(
                crop == nil || session.preparing || session.saving || !model.canEditImages(slot)
              )
              .accessibilityIdentifier("profile-photo-save")
          }
        }
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(busy || crop != nil)
        .alert("Discard changes?", isPresented: $confirmingDiscard) {
          Button("Discard changes", role: .destructive) { dismiss() }
          Button("Keep editing", role: .cancel) {}
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.png, .jpeg, .heic, .heif]) {
          result in
          switch result {
          case .success(let url):
            session.selectFile(url, securityScoped: true)
          case .failure(let error):
            if (error as NSError).code != NSUserCancelledError { session.failed = true }
          }
        }
        .onChange(of: picked) {
          guard let item = picked else { return }
          session.selectPickedPhoto {
            guard let value = try await item.loadTransferable(type: ProfilePickedPhoto.self)
            else {
              throw PhotoPreparationError.unreadableImage
            }
            return value.file
          }
        }
        .onChange(of: model.phase) { if model.phase == .saved { dismiss() } }
        .onAppear { session.slot = slot }
        .onDisappear { session.close() }
      }
    }
    @ViewBuilder private var status: some View {
      if session.preparing || model.busy || session.failed || model.phase == .uncertain
        || model.phase == .unavailable || model.phase == .changed || model.phase == .notSaved
      {
        VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
            if session.preparing { StatusRow(working: Text("Preparing edited media…")) }
            if model.busy { StatusRow(working: Text("Saving profile…")) }
            if session.failed {
              StatusRow(
                tone: .failure,
                Text("This photo could not be prepared. Choose a static photo and try again."))
            }
            if model.phase == .uncertain || model.phase == .unavailable || model.phase == .changed {
              StatusRow(
                tone: model.phase == .unavailable ? .failure : .unknown,
                Text(
                  "Return to the profile editor to review the current profile before another save."))
            } else if model.phase == .notSaved {
              StatusRow(
                tone: .failure,
                Text("The profile was not saved. Your edits are kept; try saving again."))
            }
        }
        .pageStatusBarLayout()
      }
    }
    private var busy: Bool { session.preparing || session.saving || model.busy }
    private var crop: MediaPhotoCrop? { session.crop(for: slot) }
    private func save() {
      session.save(slot: slot) { prepared in
        await model.saveImage(.photo(slot: slot, file: prepared))
      }
    }
  }
#endif
