#if canImport(UIKit)
  import CoreTransferable
  import Foundation
  import PhotosUI
  import RoostDomain
  import RoostMedia
  import RoostIdentity
  import SwiftUI
  import UIKit
  import UniformTypeIdentifiers

  private nonisolated struct ListPickedPhoto: Transferable, Sendable {
    let bytes: Data
    let fileExtension: String
    static var transferRepresentation: some TransferRepresentation {
      FileRepresentation(importedContentType: .image) { received in
        let attributes = try received.file.resourceValues(forKeys: [
          .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
        ])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
          let size = attributes.fileSize,
          (1...PhotoUploadPreparation.maximumSourceBytes).contains(size)
        else { throw PhotoPreparationError.unreadableImage }
        // The provider owns its URL. No untracked selection copy is created here.
        let bytes = try Data(contentsOf: received.file)
        guard bytes.count <= PhotoUploadPreparation.maximumSourceBytes else {
          throw PhotoPreparationError.unreadableImage
        }
        return ListPickedPhoto(bytes: bytes, fileExtension: received.file.pathExtension)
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
            work?.cancel()
            preparing = true
            work = Task {
              defer { preparing = false }
              await inspect(syntheticPhoto, fileExtension: "png")
            }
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
    @State private var source: PhotoEditSource?
    @State private var previews = DecodedPreviewImage()
    @State private var file: URL?
    @State private var mediaType: String?
    @State private var selection = CGRect(x: 0, y: 0, width: 1, height: 1)
    @State private var preparing = false
    @State private var failed = false
    @State private var cleanupFailed = false
    @State private var work: Task<Void, Never>?
    @State private var workIDs: Set<UUID> = []
    @State private var fileWorkID: UUID?

    var body: some View {
      NavigationStack {
        Form {
          Section {
            localTestPhotoButton
            PhotosPicker(selection: $picked, matching: .images, preferredItemEncoding: .current) {
              Label("Choose photo", systemImage: "photo")
            }.accessibilityIdentifier("list-banner-photo-library")
            Button("Choose file") { importing = true }
              .accessibilityIdentifier("list-banner-photo-file")
          }.disabled(preparing || model.busy.contains(listID))
          if let source, let image = previews.image(for: source) {
            Section("Preview") {
              PhotoCropCanvas(
                image: image, sourceSize: CGSize(width: source.width, height: source.height),
                aspect: .banner, selection: $selection)
              Text("Drag the corners or edges to crop. Drag inside the frame to move it.")
                .font(.footnote).foregroundStyle(.secondary)
            }.disabled(preparing || model.busy.contains(listID))
          }
          if preparing { ProgressView("Preparing edited media…") }
          if failed {
            Text("This photo could not be prepared. Choose a static photo and try again.")
          }
          ListBannerNotice(listID: listID, model: model)
          if cleanupFailed || model.fileCleanupFailed {
            Text("Temporary banner files could not be removed.")
          }

        }
        .navigationTitle(
          String(localized: "Edit list banner")
        )
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            // A chosen photo that was not saved asks before closing, as the profile photo does.
            Button("Cancel") {
              if crop != nil { confirmingDiscard = true } else { dismiss() }
            }.disabled(preparing || model.busy.contains(listID))
              .accessibilityIdentifier("list-banner-photo-cancel")
          }
          ToolbarItem(placement: .confirmationAction) {
            Button("Save") { save() }
              .primaryConfirmation()
              .disabled(crop == nil || preparing || !model.canBanner(listID))
              .accessibilityIdentifier("list-banner-photo-save")
          }
        }
        // The crop frame is dragged vertically too; a pull on it must not close the sheet.
        .interactiveDismissDisabled(preparing || model.busy.contains(listID) || crop != nil)
        .alert("Discard changes?", isPresented: $confirmingDiscard) {
          Button("Discard changes", role: .destructive) { dismiss() }
          Button("Keep editing", role: .cancel) {}
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.png, .jpeg, .heic, .heif]) {
          result in
          switch result {
          case .success(let url):
            work = Task { await inspect(url, securityScoped: true) }
          case .failure(let error):
            if (error as NSError).code != NSUserCancelledError { failed = true }
          }
        }
        .onChange(of: picked) {
          guard let item = picked else { return }
          work?.cancel()
          preparing = true
          work = Task {
            defer { preparing = false }
            do {
              guard let value = try await item.loadTransferable(type: ListPickedPhoto.self)
              else {
                throw PhotoPreparationError.unreadableImage
              }
              try Task.checkCancellation()
              await inspect(value.bytes, fileExtension: value.fileExtension)
            } catch { if !Task.isCancelled { failed = true } }
          }
        }
        .onChange(of: model.states[listID]?.bannerResult) {
          if case .confirmed = model.states[listID]?.bannerResult?.outcome { dismiss() }
        }
        .onDisappear {
          work?.cancel()
          for id in workIDs { cleanup(id) }
        }
      }
    }
    private var crop: MediaPhotoCrop? {
      guard let source else { return nil }
      return MediaPhotoCrop(
        x: selection.minX, y: selection.minY, width: selection.width,
        height: selection.height, sourceWidth: source.width, sourceHeight: source.height,
        sourceOrientation: source.orientation)
    }
    private func inspect(_ original: URL, securityScoped: Bool) async {
      preparing = true
      defer { preparing = false }
      let access = securityScoped && original.startAccessingSecurityScopedResource()
      defer { if access { original.stopAccessingSecurityScopedResource() } }
      do {
        let attributes = try original.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard attributes.isRegularFile == true, let size = attributes.fileSize,
          (1...PhotoUploadPreparation.maximumSourceBytes).contains(size),
          let type = UTType(filenameExtension: original.pathExtension)?.preferredMIMEType,
          ["image/png", "image/jpeg", "image/heic", "image/heif"].contains(type)
        else { throw PhotoPreparationError.unreadableImage }
        await inspect(type: type, fileExtension: original.pathExtension) { copy in
          try FileManager.default.copyItem(at: original, to: copy)
        }
      } catch { if !Task.isCancelled { failed = true } }
    }
    private func inspect(_ bytes: Data, fileExtension: String) async {
      guard !bytes.isEmpty, bytes.count <= PhotoUploadPreparation.maximumSourceBytes,
        let type = UTType(filenameExtension: fileExtension)?.preferredMIMEType,
        ["image/png", "image/jpeg", "image/heic", "image/heif"].contains(type)
      else {
        failed = true
        return
      }
      await inspect(type: type, fileExtension: fileExtension) { copy in
        try bytes.write(to: copy, options: [.withoutOverwriting, .completeFileProtection])
      }
    }
    private func inspect(
      type: String, fileExtension: String, copy: (URL) throws -> Void
    ) async {
      guard let files = model.files else {
        failed = true
        return
      }
      var claimed: UUID?
      do {
        let id = try files.begin(owner: owner)
        claimed = id
        workIDs.insert(id)
        let selected = try files.withDirectory(id, owner: owner) { directory in
          let file = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(
            fileExtension)
          try copy(file)
          try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
          return file
        }
        let accountOwner = owner
        let preview = try await MediaBackgroundWork.run {
          try files.withDirectory(id, owner: accountOwner) { _ in
            try PhotoUploadPreparation.inspectForEditing(selected, mediaType: type)
          }
        }
        try Task.checkCancellation()
        if let old = fileWorkID { cleanup(old) }
        fileWorkID = id
        source = preview
        file = selected
        mediaType = type
        failed = false
        selection =
          PhotoCropGeometry(source: CGSize(width: preview.width, height: preview.height))
          .preset(.banner, within: CGRect(x: 0, y: 0, width: 1, height: 1)) ?? .zero
      } catch {
        if let claimed { cleanup(claimed) }
        if !Task.isCancelled { failed = true }
      }
    }
    private func cleanup(_ id: UUID) {
      guard let files = model.files else { return }
      do {
        try files.discard(id, owner: owner)
        workIDs.remove(id)
      } catch {
        cleanupFailed = true
        model.fileCleanupFailed = true
      }
    }
    private func save() {
      guard let file, let mediaType, let source, let crop, let id = fileWorkID,
        let files = model.files
      else { return }
      preparing = true
      work = Task {
        defer { preparing = false }
        do {
          let accountOwner = owner
          let prepared = try await MediaBackgroundWork.run {
            try files.withDirectory(id, owner: accountOwner) { directory in
              try ListBannerPreparation.prepare(
                file, mediaType: mediaType, source: source,
                crop: crop, directory: directory)
            }
          }
          try Task.checkCancellation()
          preparing = false
          await model.changeBanner(prepared, id: listID)
        } catch { if !Task.isCancelled { failed = true } }
      }
    }
  }
#endif
