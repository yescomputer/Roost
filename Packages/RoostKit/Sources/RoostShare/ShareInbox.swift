public import Foundation
import RoostLinks
import UniformTypeIdentifiers

public enum ShareInboxError: Error, Sendable, Equatable {
  case storageFailed
  /// The shared file could not be read while access to it lasted.
  case sourceUnavailable
  case tooManyAttachments
  case invalidReference
}

/// One share being written. Nothing in it is visible to the app until it is committed.
public struct ShareStaging: Sendable, Equatable {
  public let id: UUID
  let directory: URL
}

/// Atomic file inbox in the App Group container (`share-inbox-v1`, protected with iOS
/// `completeUntilFirstUserAuthentication`) shared by the host app and share extension. The
/// extension writes up to four attachments and 25,000 text characters (HTTP/HTTPS links only) into
/// a staging directory and publishes the whole batch with one rename; unfinished directories stay
/// invisible and stale staging folders are pruned on inspection. The app imports entries into the
/// chosen account's drafts without sharing accounts, credentials or SwiftData across processes.
/// Copy-time validation checks counts and provider UTIs only; actual image/media type inspection
/// and byte budgets are enforced during upload preparation.
public struct ShareInbox: Sendable {
  public static let defaultAppGroupIdentifier = "group.yes.computer.roost"
  private static let extensionSuffixes = [".RoostShareExtension", ".RoostActionExtension"]

  /// Resolves the preferred App Group container identifier at runtime so custom bundle prefixes
  /// and AltStore/SideStore re-signing (`ALTAppGroups`) continue sharing the inbox container.
  public static var appGroupIdentifier: String {
    resolvedAppGroupIdentifier(
      infoDictionary: Bundle.main.infoDictionary, bundleIdentifier: Bundle.main.bundleIdentifier)
  }

  public static func resolvedAppGroupIdentifier(
    infoDictionary: [String: Any]?, bundleIdentifier: String?
  ) -> String {
    candidateAppGroupIdentifiers(infoDictionary: infoDictionary, bundleIdentifier: bundleIdentifier)
      .first ?? defaultAppGroupIdentifier
  }

  /// Ordered, deduplicated App Group candidates. When `ALTAppGroups` contains multiple groups,
  /// only a deterministic match for this app's configured/host group is preferred so host and
  /// share extension never pick different containers.
  public static func candidateAppGroupIdentifiers(
    infoDictionary: [String: Any]?, bundleIdentifier: String?
  ) -> [String] {
    var candidates: [String] = []
    func appendUnique(_ value: String?) {
      guard let raw = value else { return }
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard isValidAppGroupIdentifier(trimmed), !candidates.contains(trimmed) else { return }
      candidates.append(trimmed)
    }

    let configured = (infoDictionary?["RoostAppGroupIdentifier"] as? String)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .flatMap { isValidAppGroupIdentifier($0) ? $0 : nil }
    let derived = hostBundleIdentifier(from: bundleIdentifier).map { "group." + $0 }

    if let rawAltGroups = infoDictionary?["ALTAppGroups"] as? [String] {
      var validAltGroups: [String] = []
      for raw in rawAltGroups {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if isValidAppGroupIdentifier(trimmed), !validAltGroups.contains(trimmed) {
          validAltGroups.append(trimmed)
        }
      }
      if let matched = matchAltAppGroup(
        validAltGroups, configured: configured, derived: derived)
      {
        appendUnique(matched)
      }
    }

    appendUnique(configured)
    appendUnique(derived)
    appendUnique(defaultAppGroupIdentifier)
    return candidates
  }

  private static func matchAltAppGroup(
    _ groups: [String], configured: String?, derived: String?
  ) -> String? {
    guard !groups.isEmpty else { return nil }
    let bases = [configured, derived, defaultAppGroupIdentifier].compactMap(\.self)
    for base in bases {
      if groups.contains(base) { return base }
      let prefix = base + "."
      let matches = groups.filter { group in
        guard group.hasPrefix(prefix) else { return false }
        let suffix = group.dropFirst(prefix.count)
        return !suffix.isEmpty && !suffix.contains(".")
      }
      if matches.count == 1 { return matches[0] }
    }
    return groups.count == 1 ? groups[0] : nil
  }

  private static func isValidAppGroupIdentifier(_ value: String) -> Bool {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.hasPrefix("group.") && trimmed.count > "group.".count && !trimmed.contains("$(")
  }

  private static func hostBundleIdentifier(from bundleIdentifier: String?) -> String? {
    guard var identifier = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
      !identifier.isEmpty
    else { return nil }
    for suffix in extensionSuffixes where identifier.hasSuffix(suffix) {
      identifier = String(identifier.dropLast(suffix.count))
      break
    }
    return identifier.isEmpty ? nil : identifier
  }
  /// The same limit as the composer's.
  public static let maximumAttachments = 4
  public static let maximumTextLength = 25_000
  /// A staging directory this old belongs to an extension that was ended before it committed.
  public static let stagingLifetime: TimeInterval = 60 * 60
  static let formatVersion = 1
  static let manifestName = "item.json"
  static let stagingPrefix = ".staging-"

  public let root: URL

  public init(container: URL) {
    root = container.appendingPathComponent("share-inbox-v1", isDirectory: true)
  }

  /// The inbox in the first accessible app group container; nil when unavailable.
  public static func shared() -> ShareInbox? {
    let candidates = candidateAppGroupIdentifiers(
      infoDictionary: Bundle.main.infoDictionary, bundleIdentifier: Bundle.main.bundleIdentifier)
    for identifier in candidates {
      if let container = FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: identifier)
      {
        return ShareInbox(container: container)
      }
    }
    return nil
  }

  /// Keeps only http and https links that name a host.
  public static func webLink(_ url: URL) -> URL? {
    guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
      url.host?.isEmpty == false
    else { return nil }
    return url
  }

  // MARK: Writing (the extension)

  public func stage() throws -> ShareStaging {
    let id = UUID()
    let directory = root.appendingPathComponent(Self.stagingPrefix + id.uuidString)
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try protect(root)
      try protect(directory)
    } catch {
      try? FileManager.default.removeItem(at: directory)
      throw ShareInboxError.storageFailed
    }
    return ShareStaging(id: id, directory: directory)
  }

  /// Copies one shared file into the staging directory while access to it lasts. Each index
  /// names one file, so a failed copy can be retried under the same index.
  public func copy(
    _ source: URL, typeIdentifier: String, index: Int, into staging: ShareStaging
  )
    throws -> SharedAttachment
  {
    guard (0..<Self.maximumAttachments).contains(index) else {
      throw ShareInboxError.tooManyAttachments
    }
    let scoped = source.startAccessingSecurityScopedResource()
    defer { if scoped { source.stopAccessingSecurityScopedResource() } }
    var ext = source.pathExtension
    if ext.isEmpty { ext = UTType(typeIdentifier)?.preferredFilenameExtension ?? "" }
    ext = String(ext.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(8))
    let name = "attachment-\(index)" + (ext.isEmpty ? "" : "." + ext)
    let destination = staging.directory.appendingPathComponent(name)
    try? FileManager.default.removeItem(at: destination)
    do { try FileManager.default.copyItem(at: source, to: destination) } catch {
      try? FileManager.default.removeItem(at: destination)
      throw ShareInboxError.sourceUnavailable
    }
    let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size])
      .flatMap { ($0 as? NSNumber)?.intValue }
    return SharedAttachment(fileName: name, typeIdentifier: typeIdentifier, byteCount: size ?? 0)
  }

  /// Deep link that opens the host app's matching handoff surface after saving an inbox item.
  public static func openURL(for destination: ShareDestination) -> URL {
    let target: LinkTarget
    switch destination {
    case .draft:
      target = .shareCompose
    case .message(let conversationID):
      target = .shareChat(conversationID: ShareDestination.sanitizedConversationID(conversationID))
    }
    return LinkGrammar.encodeNative(target) ?? URL(string: "roost://share/compose")!
  }

  /// Writes the manifest and moves the staged directory into place in one rename, so the app
  /// never sees half an entry. Text past the limit is cut; links other than http(s) are dropped.
  @discardableResult
  public func commit(
    _ staging: ShareStaging, text: String, link: URL?, attachments: [SharedAttachment],
    destination: ShareDestination = .draft, now: Date = Date()
  ) throws -> SharedItem {
    guard attachments.count <= Self.maximumAttachments else {
      throw ShareInboxError.tooManyAttachments
    }
    let normalizedDestination: ShareDestination
    switch destination {
    case .draft:
      normalizedDestination = .draft
    case .message(let conversationID):
      normalizedDestination = .message(
        conversationID: ShareDestination.sanitizedConversationID(conversationID))
    }
    let item = SharedItem(
      id: staging.id, createdAt: now, text: String(text.prefix(Self.maximumTextLength)),
      link: link.flatMap(Self.webLink), attachments: attachments,
      destination: normalizedDestination)
    guard valid(item, in: staging.directory) else { throw ShareInboxError.invalidReference }
    let manifest = SharedItemManifest(
      version: Self.formatVersion, createdAt: item.createdAt, text: item.text, link: item.link,
      attachments: item.attachments,
      destination: normalizedDestination == .draft ? nil : normalizedDestination)
    do {
      try JSONEncoder().encode(manifest).write(
        to: staging.directory.appendingPathComponent(Self.manifestName), options: .atomic)
      try FileManager.default.moveItem(at: staging.directory, to: directory(for: staging.id))
    } catch { throw ShareInboxError.storageFailed }
    return item
  }

  public func discard(_ staging: ShareStaging) {
    try? FileManager.default.removeItem(at: staging.directory)
  }

  // MARK: Reading (the app)

  /// Every committed entry. Entries from a newer build are kept for it; damaged ones are
  /// removed and counted. Staging directories left by an ended extension are cleaned up.
  /// With an explicit selection, all other entries and staging directories stay untouched.
  /// This lets isolated native-extension verification consume only its own receipt.
  public func pending(now: Date = Date(), only itemIDs: Set<UUID>? = nil) -> SharedItemBatch {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
    var items: [SharedItem] = []
    var unsupported: [UnsupportedSharedItem] = []
    var discarded = 0
    for name in names.sorted() {
      if name.hasPrefix(Self.stagingPrefix) {
        if itemIDs == nil { removeIfStale(root.appendingPathComponent(name), now: now) }
        continue
      }
      guard let id = UUID(uuidString: name), id.uuidString == name else { continue }
      guard itemIDs?.contains(id) ?? true else { continue }
      switch read(id) {
      case .item(let item): items.append(item)
      case .unsupported(let version):
        unsupported.append(UnsupportedSharedItem(id: id, version: version))
      case .corrupt:
        try? FileManager.default.removeItem(at: directory(for: id))
        discarded += 1
      }
    }
    items.sort { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
    return SharedItemBatch(items: items, unsupported: unsupported, discarded: discarded)
  }

  /// Resolves an entry's file inside that entry's directory; any other path is rejected.
  public func fileURL(for attachment: SharedAttachment, of item: SharedItem) throws -> URL {
    let url = directory(for: item.id).appendingPathComponent(attachment.fileName)
    guard Self.validName(attachment.fileName), FileManager.default.fileExists(atPath: url.path)
    else { throw ShareInboxError.invalidReference }
    return url
  }

  public func remove(_ id: UUID) throws {
    let url = directory(for: id)
    guard FileManager.default.fileExists(atPath: url.path) else { return }
    do { try FileManager.default.removeItem(at: url) } catch {
      throw ShareInboxError.storageFailed
    }
  }

  // MARK: Private

  private enum Entry {
    case item(SharedItem)
    case unsupported(Int)
    case corrupt
  }

  private func directory(for id: UUID) -> URL { root.appendingPathComponent(id.uuidString) }

  private func read(_ id: UUID) -> Entry {
    let directory = directory(for: id)
    guard let data = try? Data(contentsOf: directory.appendingPathComponent(Self.manifestName)),
      let version = try? JSONDecoder().decode(SharedItemVersion.self, from: data).version
    else { return .corrupt }
    guard version == Self.formatVersion else {
      return version > Self.formatVersion ? .unsupported(version) : .corrupt
    }
    guard let manifest = try? JSONDecoder().decode(SharedItemManifest.self, from: data) else {
      return .corrupt
    }
    let destination: ShareDestination
    switch manifest.destination ?? .draft {
    case .draft:
      destination = .draft
    case .message(let conversationID):
      destination = .message(
        conversationID: ShareDestination.sanitizedConversationID(conversationID))
    }
    let item = SharedItem(
      id: id, createdAt: manifest.createdAt, text: manifest.text, link: manifest.link,
      attachments: manifest.attachments, destination: destination)
    return valid(item, in: directory) ? .item(item) : .corrupt
  }

  private func valid(_ item: SharedItem, in directory: URL) -> Bool {
    let names = item.attachments.map(\.fileName)
    return item.attachments.count <= Self.maximumAttachments
      && item.text.count <= Self.maximumTextLength
      && item.link.map { Self.webLink($0) != nil } ?? true
      && Set(names).count == names.count
      && names.allSatisfy {
        Self.validName($0)
          && FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
      }
  }

  private static func validName(_ name: String) -> Bool {
    !name.isEmpty && name.count <= 64 && !name.hasPrefix(".") && !name.contains("/")
      && !name.contains("\\") && name != manifestName
  }

  private func removeIfStale(_ url: URL, now: Date) {
    let modified =
      (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
    if modified.map({ now.timeIntervalSince($0) > Self.stagingLifetime }) ?? true {
      try? FileManager.default.removeItem(at: url)
    }
  }

  private func protect(_ directory: URL) throws {
    #if os(iOS)
      try FileManager.default.setAttributes(
        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
        ofItemAtPath: directory.path)
    #endif
  }
}
