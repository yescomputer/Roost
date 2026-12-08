#if canImport(UIKit)
  import CoreTransferable
  import Foundation
  import PhotosUI
  import RoostDomain
  import RoostMedia
  import SwiftUI
  import UIKit
  import UniformTypeIdentifiers

  private nonisolated struct ProfilePickedPhoto: Transferable, Sendable {
    let file: URL
    static var transferRepresentation: some TransferRepresentation {
      FileRepresentation(importedContentType: .image) { received in
        let attributes = try received.file.resourceValues(forKeys: [
          .isRegularFileKey, .fileSizeKey,
        ])
        guard attributes.isRegularFile == true, let size = attributes.fileSize,
          (1...PhotoUploadPreparation.maximumSourceBytes).contains(size)
        else { throw PhotoPreparationError.unreadableImage }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
          .appendingPathExtension(received.file.pathExtension)
        try FileManager.default.copyItem(at: received.file, to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return ProfilePickedPhoto(file: file)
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
    @State private var source: PhotoEditSource?
    @State private var previews = DecodedPreviewImage()
    @State private var file: URL?
    @State private var mediaType: String?
    @State private var horizontal = 0.5
    @State private var vertical = 0.5
    @State private var zoom = 1.0
    @State private var preparing = false
    @State private var failed = false
    @State private var confirmingDiscard = false
    @State private var work: Task<Void, Never>?
    @State private var directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString)

    var body: some View {
      NavigationStack {
        Form {
          Section {
            PhotosPicker(selection: $picked, matching: .images, preferredItemEncoding: .current) {
              Label("Choose photo", systemImage: "photo")
            }.accessibilityIdentifier("profile-photo-library")
            Button("Choose file") { importing = true }.accessibilityIdentifier("profile-photo-file")
          }.disabled(preparing || model.busy)
          if let source, let image = previews.image(for: source), let crop {
            Section("Preview") {
              Image(uiImage: image).resizable().scaledToFit()
                .overlay {
                  GeometryReader { geometry in
                    Rectangle().stroke(.white, lineWidth: 3).shadow(color: .black, radius: 1)
                      .frame(
                        width: geometry.size.width * crop.width,
                        height: geometry.size.height * crop.height
                      )
                      .position(
                        x: geometry.size.width * (crop.x + crop.width / 2),
                        y: geometry.size.height * (crop.y + crop.height / 2))
                  }.allowsHitTesting(false)
                }.accessibilityIdentifier("profile-photo-preview")
              slider("Horizontal position", value: $horizontal, range: 0...1)
              slider("Vertical position", value: $vertical, range: 0...1)
              slider("Zoom", value: $zoom, range: 1...4)
              Text("Only the selected crop is uploaded. Image metadata is removed.")
                .font(.footnote).foregroundStyle(.secondary)
            }.disabled(preparing || model.busy)
          }
          if preparing { ProgressView("Preparing edited media…") }
          if model.busy { ProgressView("Saving profile") }
          if failed {
            Text("This photo could not be prepared. Choose a static photo and try again.")
          }
          if model.phase == .uncertain || model.phase == .unavailable || model.phase == .changed {
            Text("Return to the profile editor to review the current profile before another save.")
          } else if model.phase == .notSaved {
            Text("The profile was not saved. Your edits are kept; try saving again.")
          }
        }
        .navigationTitle(
          slot == .avatar ? String(localized: "Edit avatar") : String(localized: "Edit banner")
        )
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            // A chosen photo that was not saved asks before closing.
            Button("Cancel") {
              if crop != nil { confirmingDiscard = true } else { dismiss() }
            }.disabled(preparing || model.busy)
              .accessibilityIdentifier("profile-photo-cancel")
          }
          ToolbarItem(placement: .confirmationAction) {
            Button("Save") { save() }
              .primaryConfirmation()
              .disabled(crop == nil || preparing || !model.canEditImages(slot))
              .accessibilityIdentifier("profile-photo-save")
          }
        }
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(preparing || model.busy || crop != nil)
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
              guard let value = try await item.loadTransferable(type: ProfilePickedPhoto.self)
              else {
                throw PhotoPreparationError.unreadableImage
              }
              defer { try? FileManager.default.removeItem(at: value.file) }
              try Task.checkCancellation()
              await inspect(value.file, securityScoped: false)
            } catch { if !Task.isCancelled { failed = true } }
          }
        }
        .onChange(of: model.phase) { if model.phase == .saved { dismiss() } }
        .onDisappear {
          work?.cancel()
          try? FileManager.default.removeItem(at: directory)
        }
      }
    }
    private var crop: MediaPhotoCrop? {
      guard let source else { return nil }
      return try? ProfilePhotoPreparation.crop(
        source, slot: slot,
        horizontal: horizontal, vertical: vertical, zoom: zoom)
    }
    private func slider(
      _ label: LocalizedStringKey, value: Binding<Double>, range: ClosedRange<Double>
    ) -> some View {
      VStack(alignment: .leading) {
        Text(label)
        Slider(value: value, in: range)
      }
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
        try FileManager.default.createDirectory(
          at: directory, withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
        let copy = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(
          original.pathExtension)
        try FileManager.default.copyItem(at: original, to: copy)
        let preview = try await MediaBackgroundWork.inspectPhotoForEditing(copy, mediaType: type)
        try Task.checkCancellation()
        if let old = file { try? FileManager.default.removeItem(at: old) }
        source = preview
        file = copy
        mediaType = type
        failed = false
        horizontal = 0.5
        vertical = 0.5
        zoom = 1
      } catch { if !Task.isCancelled { failed = true } }
    }
    private func save() {
      guard let file, let mediaType, let source, let crop else { return }
      preparing = true
      work = Task {
        defer { preparing = false }
        do {
          let directory = directory
          let prepared = try await MediaBackgroundWork.run {
            try ProfilePhotoPreparation.prepare(
              file, mediaType: mediaType, source: source,
              crop: crop, directory: directory, slot: slot)
          }
          try Task.checkCancellation()
          preparing = false
          await model.saveImage(.photo(slot: slot, file: prepared))
        } catch { if !Task.isCancelled { failed = true } }
      }
    }
  }
#endif
