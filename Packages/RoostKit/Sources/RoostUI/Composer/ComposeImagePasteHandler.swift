import Foundation
import UniformTypeIdentifiers

/// Pure eligibility and UTI selection rules for pasted or dropped composer images.
nonisolated struct ComposerImageImportBudget: Sendable, Equatable {
  let maximumCount: Int
  let currentCount: Int
  let canAddAttachment: Bool

  var remainingSlots: Int {
    guard canAddAttachment else { return 0 }
    return max(0, maximumCount - currentCount)
  }

  func accepts(incomingCount: Int) -> Bool {
    incomingCount > 0 && incomingCount <= remainingSlots
  }

  func preferredImageTypeIdentifier(among identifiers: [String]) -> String? {
    Self.preferredImageTypeIdentifier(among: identifiers)
  }

  /// Picks the most portable raster image UTI advertised by a paste or drop provider.
  static func preferredImageTypeIdentifier(among identifiers: [String]) -> String? {
    let preferredOrder: [UTType] = [.png, .jpeg, .heic, .heif, .gif, .webP]
    let types = identifiers.compactMap { UTType($0) }.filter { $0.conforms(to: .image) }
    guard !types.isEmpty else { return nil }
    for preferred in preferredOrder {
      if let match = types.first(where: { $0 == preferred || $0.conforms(to: preferred) }) {
        return match.identifier
      }
    }
    return types.first?.identifier
  }
}

#if canImport(UIKit)
  import RoostDomain
  import UIKit

  /// Intercepts pasted and dragged images in the plain-text composer without interfering with
  /// standard text paste or drag-and-drop.
  @MainActor final class ComposeImagePasteHandler: NSObject, UITextPasteDelegate, UITextDropDelegate
  {
    var canImport: () -> Bool
    var onImages: ([NSItemProvider]) -> Void
    private let handledDrops = NSHashTable<NSItemProvider>.weakObjects()
    private var pendingPasteProviders: [NSItemProvider] = []
    private var flushScheduled = false

    init(canImport: @escaping () -> Bool, onImages: @escaping ([NSItemProvider]) -> Void) {
      self.canImport = canImport
      self.onImages = onImages
    }

    // MARK: UITextPasteDelegate

    func textPasteConfigurationSupporting(
      _ textPasteConfigurationSupporting: any UITextPasteConfigurationSupporting,
      transform item: any UITextPasteItem
    ) {
      let provider = item.itemProvider
      guard Self.containsImage(provider) else {
        item.setDefaultResult()
        return
      }
      if handledDrops.contains(provider) {
        item.setNoResult()
        return
      }
      guard canImport() else {
        item.setNoResult()
        return
      }
      item.setNoResult()
      pendingPasteProviders.append(provider)
      schedulePasteFlush()
    }

    // MARK: UITextDropDelegate

    func textDroppableView(
      _ textDroppableView: any UIView & UITextDroppable,
      proposalForDrop drop: any UITextDropRequest
    ) -> UITextDropProposal {
      let hasImages = drop.dropSession.items.contains { Self.containsImage($0.itemProvider) }
      if hasImages && !canImport() {
        return UITextDropProposal(operation: .forbidden)
      }
      return UITextDropProposal(operation: .copy)
    }

    func textDroppableView(
      _ textDroppableView: any UIView & UITextDroppable,
      willPerformDrop drop: any UITextDropRequest
    ) {
      guard canImport() else { return }
      var providers: [NSItemProvider] = []
      for item in drop.dropSession.items {
        let provider = item.itemProvider
        guard Self.containsImage(provider), !handledDrops.contains(provider) else { continue }
        handledDrops.add(provider)
        providers.append(provider)
      }
      guard !providers.isEmpty else { return }
      onImages(providers)
    }

    private func schedulePasteFlush() {
      guard !flushScheduled else { return }
      flushScheduled = true
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.flushScheduled = false
        let batch = self.pendingPasteProviders
        self.pendingPasteProviders.removeAll()
        guard !batch.isEmpty, self.canImport() else { return }
        self.onImages(batch)
      }
    }

    static func containsImage(_ provider: NSItemProvider) -> Bool {
      ComposerImageImportBudget.preferredImageTypeIdentifier(
        among: provider.registeredTypeIdentifiers) != nil
        || provider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
    }

    /// Copies each provider's image into a temporary file before the provider reclaims its
    /// representation, returning Sendable attachments for `ComposerModel.addPickedAttachments`.
    /// An image that could not be read is nil in its place; the others still import.
    static func copyTemporaryImages(from providers: [NSItemProvider]) async throws
      -> [ComposerPickedAttachment?]
    {
      var copied: [ComposerPickedAttachment?] = []
      for provider in providers {
        do {
          try Task.checkCancellation()
          copied.append(try await copySingleImage(from: provider))
        } catch is CancellationError {
          for item in copied.compactMap(\.self) {
            try? FileManager.default.removeItem(at: item.url)
          }
          throw CancellationError()
        } catch {
          copied.append(nil)
        }
      }
      return copied
    }

    private static func copySingleImage(from provider: NSItemProvider) async throws
      -> ComposerPickedAttachment?
    {
      let typeIdentifier =
        ComposerImageImportBudget.preferredImageTypeIdentifier(
          among: provider.registeredTypeIdentifiers) ?? UTType.image.identifier
      return try await withCheckedThrowingContinuation { continuation in
        _ = provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, error in
          if let error {
            continuation.resume(throwing: error)
            return
          }
          guard let url else {
            continuation.resume(returning: nil)
            return
          }
          let resolvedType =
            UTType(filenameExtension: url.pathExtension) ?? UTType(typeIdentifier) ?? .png
          let ext =
            url.pathExtension.isEmpty
            ? (resolvedType.preferredFilenameExtension ?? "png") : url.pathExtension
          let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("roost-pasted-\(UUID().uuidString)")
            .appendingPathExtension(ext)
          do {
            try FileManager.default.copyItem(at: url, to: target)
            continuation.resume(
              returning: ComposerPickedAttachment(
                url: target, contentType: resolvedType.preferredMIMEType))
          } catch {
            try? FileManager.default.removeItem(at: target)
            continuation.resume(throwing: error)
          }
        }
      }
    }
  }
#endif
