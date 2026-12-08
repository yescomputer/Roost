public import Foundation
import UniformTypeIdentifiers

/// What a share contained once read into a staging directory.
public struct ShareContent: Sendable, Equatable {
  public var text: String
  public var link: URL?
  public var attachments: [SharedAttachment]
  /// Items Roost does not keep: other file types, other links, files past the limit and files
  /// that could not be read.
  public var skipped: Int
  /// The text was longer than the inbox keeps and was cut.
  public var textTrimmed: Bool

  public init(
    text: String = "", link: URL? = nil, attachments: [SharedAttachment] = [], skipped: Int = 0,
    textTrimmed: Bool = false
  ) {
    self.text = text
    self.link = link
    self.attachments = attachments
    self.skipped = skipped
    self.textTrimmed = textTrimmed
  }

  public var isEmpty: Bool { text.isEmpty && link == nil && attachments.isEmpty }
}

/// Reads the items the share sheet hands the extension. Videos and images are copied into the
/// staging directory while the system keeps their temporary files; one web link and the text
/// are kept as they are. Everything else is only counted.
public enum ShareReader {
  public static func read(
    _ items: [NSExtensionItem], inbox: ShareInbox, staging: ShareStaging
  ) async -> ShareContent {
    var texts: [String] = []
    var providers: [NSItemProvider] = []
    for item in items {
      if let text = item.attributedContentText?.string { texts.append(text) }
      providers.append(contentsOf: item.attachments ?? [])
    }
    return await read(texts: texts, providers: providers, inbox: inbox, staging: staging)
  }

  public static func read(
    texts: [String], providers: [NSItemProvider], inbox: ShareInbox, staging: ShareStaging
  ) async -> ShareContent {
    var content = ShareContent()
    var parts: [String] = []
    func add(_ text: String) {
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty, !parts.contains(trimmed) { parts.append(trimmed) }
    }
    texts.forEach(add)
    for provider in providers {
      if let type = fileType(of: provider) {
        guard content.attachments.count < ShareInbox.maximumAttachments else {
          content.skipped += 1
          continue
        }
        if let attachment = await copy(
          provider, type: type, index: content.attachments.count, inbox: inbox, staging: staging)
        {
          content.attachments.append(attachment)
        } else {
          content.skipped += 1
        }
      } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
        let link = await loadLink(from: provider).flatMap(ShareInbox.webLink)
        if let link, content.link == nil { content.link = link } else { content.skipped += 1 }
      } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
        if let text = await loadText(from: provider) {
          add(text)
        } else {
          content.skipped += 1
        }
      } else {
        content.skipped += 1
      }
    }
    let text = parts.joined(separator: "\n")
    content.textTrimmed = text.count > ShareInbox.maximumTextLength
    content.text = String(text.prefix(ShareInbox.maximumTextLength))
    return content
  }

  /// The video or image type a provider offers, preferring the type it registered first.
  static func fileType(of provider: NSItemProvider) -> UTType? {
    let types = provider.registeredContentTypes
    return types.first { $0.conforms(to: .movie) } ?? types.first { $0.conforms(to: .image) }
  }

  private static func copy(
    _ provider: NSItemProvider, type: UTType, index: Int, inbox: ShareInbox,
    staging: ShareStaging
  ) async -> SharedAttachment? {
    await withCheckedContinuation { continuation in
      _ = provider.loadFileRepresentation(for: type, openInPlace: false) { url, _, _ in
        // The temporary file is removed once this returns, so it is copied here.
        continuation.resume(
          returning: url.flatMap {
            try? inbox.copy($0, typeIdentifier: type.identifier, index: index, into: staging)
          })
      }
    }
  }

  private static func loadLink(from provider: NSItemProvider) async -> URL? {
    await withCheckedContinuation { continuation in
      _ = provider.loadObject(ofClass: URL.self) { value, _ in
        continuation.resume(returning: value)
      }
    }
  }

  private static func loadText(from provider: NSItemProvider) async -> String? {
    await withCheckedContinuation { continuation in
      _ = provider.loadObject(ofClass: String.self) { value, _ in
        continuation.resume(returning: value)
      }
    }
  }
}
