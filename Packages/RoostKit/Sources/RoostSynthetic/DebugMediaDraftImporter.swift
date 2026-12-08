#if DEBUG
  import RoostLive
  import RoostPlatform
  public import Foundation
  public import RoostDomain
  public import RoostIdentity

  /// A local, one-use fixture handoff for manual media verification. It never uploads or
  /// publishes; the person must open the resulting saved draft and use the ordinary editor.
  public nonisolated struct DebugMediaDraftImporter: Sendable {
    public nonisolated struct Request: Codable, Sendable {
      public nonisolated struct File: Codable, Sendable {
        public let name: String
        public let contentType: String
        public let sha256: String
      }
      public let id: UUID
      public let ownerUserID: String
      public let target: DraftTarget
      public let text: String
      public let files: [File]
    }
    public nonisolated enum Failure: Error { case invalid, alreadyClaimed }
    private let root: URL
    public init(root: URL) { self.root = root }

    public static func identifier(arguments: [String]) -> UUID? {
      let positions = arguments.indices.filter { arguments[$0] == "--roost-local-media-draft" }
      guard positions.count == 1, let index = positions.first, arguments.indices.contains(index + 1)
      else { return nil }
      return UUID(uuidString: arguments[index + 1])
    }

    public func importDraft(
      id: UUID, owner: AccountRef, drafts: any DraftStoring, attachments: any AttachmentStoring
    ) async throws -> Draft? {
      try await drafts.validateOwner(owner)
      let folder = root.appendingPathComponent(id.uuidString, isDirectory: true)
      let input = folder.appendingPathComponent("request.json")
      guard FileManager.default.fileExists(atPath: input.path) else { return nil }
      let canonicalFolder = folder.standardizedFileURL
      guard folder.resolvingSymlinksInPath().standardizedFileURL == canonicalFolder,
        input.resolvingSymlinksInPath().deletingLastPathComponent() == canonicalFolder,
        try input.resourceValues(forKeys: [.fileSizeKey]).fileSize.map({ $0 <= 16_384 }) == true
      else { throw Failure.invalid }
      let request = try JSONDecoder().decode(Request.self, from: Data(contentsOf: input))
      guard request.id == id, request.ownerUserID == owner.id.userID,
        MixedMediaIntent.supportedTarget(request.target), (2...4).contains(request.files.count),
        Set(request.files.map(\.name)).count == request.files.count,
        try await drafts.draft(id, owner: owner) == nil
      else { throw Failure.invalid }
      var sources: [(URL, String)] = []
      for file in request.files {
        guard !file.name.isEmpty, !file.name.hasPrefix("."), !file.name.contains("/"),
          !file.name.contains("\\"), file.sha256.count == 64
        else { throw Failure.invalid }
        let source = folder.appendingPathComponent(file.name)
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard source.resolvingSymlinksInPath().deletingLastPathComponent() == canonicalFolder,
          values.isRegularFile == true, let bytes = values.fileSize, (1...8_388_608).contains(bytes)
        else { throw Failure.invalid }
        let hash = try Data(contentsOf: source).sha256Hex
        guard hash == file.sha256 else { throw Failure.invalid }
        sources.append((source, file.contentType))
      }
      let shape = sources.map {
        DraftAttachment(relativePath: "fixture", contentType: $0.1, byteCount: 1)
      }
      guard PostMediaComposition.classify(shape) == .photoVideo else { throw Failure.invalid }
      try await drafts.validateOwner(owner)
      let claim = folder.appendingPathComponent("claimed.json")
      guard !FileManager.default.fileExists(atPath: claim.path) else {
        throw Failure.alreadyClaimed
      }
      // Atomic local claim prevents cold launch from repeating an interrupted fixture import.
      try FileManager.default.moveItem(at: input, to: claim)
      var imported: [DraftAttachment] = []
      do {
        for (source, type) in sources {
          try Task.checkCancellation()
          let copy = try attachments.importFile(from: source, owner: owner, contentType: type)
          imported.append(copy)
          let expected = request.files[imported.count - 1].sha256
          let copiedHash = try Data(contentsOf: attachments.url(for: copy, owner: owner.id))
            .sha256Hex
          guard copiedHash == expected else { throw Failure.invalid }
        }
        return try await drafts.save(
          Draft(
            id: id, owner: owner.id, target: request.target, text: request.text,
            attachments: imported),
          owner: owner)
      } catch {
        for file in imported { try? attachments.remove(file, owner: owner.id) }
        throw error
      }
    }
  }
#endif
