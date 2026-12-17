import Foundation
import RoostIdentity

struct MediaBlobIdentity: Hashable, Sendable {
  let namespace: String
  let hash: String
}

struct MediaCacheFiles: Sendable {
  let root: URL
  let writer: AtomicCacheFile
  init(root: URL, writer: AtomicCacheFile = AtomicCacheFile()) {
    self.root = root.appendingPathComponent("roost-media-v1", isDirectory: true)
    self.writer = writer
  }
  static func digest(_ data: Data) -> String {
    data.sha256Hex
  }
  static func validDigest(_ value: String) -> Bool {
    value.utf8.count == 64
      && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
  func location(namespace: String, blob: String) throws -> URL {
    guard Self.validDigest(namespace), Self.validDigest(blob) else {
      throw MediaCacheError.corruptIndex
    }
    let directory = root.appendingPathComponent(namespace, isDirectory: true)
    let file = directory.appendingPathComponent(blob + ".blob")
    for url in [root, directory, file] { try rejectSymlink(url) }
    return file
  }
  /// Blobs are named by their content digest, so an existing blob of the same size is kept.
  /// The disposable cache is not synchronized to storage: a sibling temporary file is renamed
  /// into place, which never exposes torn bytes, and a lost write is only a later cache miss.
  func write(_ data: Data, namespace: String, blob: String) throws {
    let file = try location(namespace: namespace, blob: blob)
    let manager = FileManager.default
    if let size = (try? manager.attributesOfItem(atPath: file.path))?[.size] as? NSNumber,
      size.intValue == data.count
    {
      return
    }
    if !manager.fileExists(atPath: root.path) {
      try manager.createDirectory(at: root, withIntermediateDirectories: true)
      // Set once on the root: everything below it is excluded with it.
      var directory = root
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try directory.setResourceValues(values)
    }
    let directory = file.deletingLastPathComponent()
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    let temporary = directory.appendingPathComponent(
      Self.temporaryPrefix + UUID().uuidString + Self.temporarySuffix)
    do {
      if let stage = writer.stage {
        try stage(data, temporary)
      } else {
        try AtomicCacheFile.writeStage(data, temporary, synchronize: nil)
      }
      try Task.checkCancellation()
      do {
        try manager.moveItem(at: temporary, to: file)
      } catch CocoaError.fileWriteFileExists {
        // A concurrent writer published the same content-addressed blob first.
        _ = try manager.replaceItemAt(file, withItemAt: temporary, options: .usingNewMetadataOnly)
      }
    } catch {
      try? manager.removeItem(at: temporary)
      throw error
    }
  }
  static let temporaryPrefix = ".write-"
  static let temporarySuffix = ".tmp"
  /// One bounded read of exactly `expectedBytes`; a file of any other size is a miss.
  func read(namespace: String, blob: String, expectedBytes: Int) throws -> Data? {
    let file = try location(namespace: namespace, blob: blob)
    guard expectedBytes >= 0, FileManager.default.fileExists(atPath: file.path) else { return nil }
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    guard try handle.seekToEnd() == UInt64(expectedBytes) else { return nil }
    try handle.seek(toOffset: 0)
    let data = try handle.read(upToCount: expectedBytes) ?? Data()
    return data.count == expectedBytes ? data : nil
  }
  func remove(namespace: String, blob: String) throws {
    let file = try location(namespace: namespace, blob: blob)
    if FileManager.default.fileExists(atPath: file.path) {
      try FileManager.default.removeItem(at: file)
    }
  }
  func remove(_ blobs: some Sequence<MediaBlobIdentity>) throws {
    let manager = FileManager.default
    var checkedRoot = false
    var checkedDirectories: Set<String> = []
    for item in blobs {
      guard Self.validDigest(item.namespace), Self.validDigest(item.hash) else {
        throw MediaCacheError.corruptIndex
      }
      if !checkedRoot {
        try rejectSymlink(root)
        checkedRoot = true
      }
      let directory = root.appendingPathComponent(item.namespace, isDirectory: true)
      if checkedDirectories.insert(item.namespace).inserted {
        try rejectSymlink(directory)
      }
      let file = directory.appendingPathComponent(item.hash + Self.blobSuffix)
      try rejectSymlink(file)
      _ = try Self.removeItemIgnoringMissing(file, manager: manager)
    }
  }
  static let retiredDirectoryPrefix = ".removing-"
  private static let uuidUTF8Count = 36

  static func isRetiredDirectoryName(_ name: String) -> Bool {
    guard name.hasPrefix(retiredDirectoryPrefix) else { return false }
    let rawUUID = name.dropFirst(retiredDirectoryPrefix.count)
    guard rawUUID.utf8.count == uuidUTF8Count,
      rawUUID.utf8.allSatisfy({
        (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) || $0 == 45
      })
    else { return false }
    return UUID(uuidString: String(rawUUID)) != nil
  }

  private func retiredDirectoryURL(named name: String) throws -> URL {
    guard Self.isRetiredDirectoryName(name) else {
      throw MediaCacheError.unsafePath
    }
    let directory = root.appendingPathComponent(name, isDirectory: false)
    guard
      directory.deletingLastPathComponent().standardizedFileURL.path
        == root.standardizedFileURL.path
    else {
      throw MediaCacheError.unsafePath
    }
    return directory
  }

  struct RemovalCandidates {
    fileprivate var namespaces: [String] = []
    fileprivate var leftovers: [String] = []
  }

  private func entries(_ directory: URL) throws -> [String] {
    do {
      return try FileManager.default.contentsOfDirectory(atPath: directory.path)
    } catch {
      if Self.isMissingFileError(error) { return [] }
      throw error
    }
  }

  /// Reject symlinks before touching SQLite. The actor does not yield between this
  /// preflight and staging, and staging checks each directory again before moving it.
  func removalCandidates(where remove: (String) -> Bool) throws -> RemovalCandidates {
    try rejectSymlink(root)
    var plan = RemovalCandidates()
    for name in try entries(root) {
      if Self.validDigest(name), remove(name) {
        try rejectSymlink(root.appendingPathComponent(name, isDirectory: false))
        plan.namespaces.append(name)
      } else if Self.isRetiredDirectoryName(name) {
        let directory = try retiredDirectoryURL(named: name)
        if try Self.isValidNamespaceDirectory(directory) { plan.leftovers.append(name) }
      }
    }
    return plan
  }

  private func stageNamespaceDirectory(_ namespace: String, manager: FileManager) throws -> String?
  {
    guard Self.validDigest(namespace) else { throw MediaCacheError.corruptIndex }
    let directory = root.appendingPathComponent(namespace, isDirectory: false)
    let values: URLResourceValues
    do {
      values = try directory.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
    } catch {
      if Self.isMissingFileError(error) { return nil }
      throw error
    }
    if values.isSymbolicLink == true {
      throw MediaCacheError.unsafePath
    }
    guard values.isDirectory == true else { return nil }
    for _ in 0..<4 {
      let retiredName = Self.retiredDirectoryPrefix + UUID().uuidString
      let destination = try retiredDirectoryURL(named: retiredName)
      do {
        try manager.moveItem(at: directory, to: destination)
        return retiredName
      } catch CocoaError.fileWriteFileExists {
        continue
      } catch {
        if Self.isMissingFileError(error) { return nil }
        throw error
      }
    }
    throw CocoaError(.fileWriteFileExists)
  }

  /// Give each removed namespace a unique name. A new write can safely reuse the
  /// original path while the old directory is being removed in the background.
  func stageRemoval(_ candidates: RemovalCandidates) throws -> [String] {
    try rejectSymlink(root)
    var retired = candidates.leftovers
    for namespace in candidates.namespaces {
      if let name = try stageNamespaceDirectory(namespace, manager: .default) {
        retired.append(name)
      }
    }
    return retired
  }

  /// Removes previously staged `.removing-<UUID>` directories off the persistence actor.
  /// Re-verifies root and each directory boundary immediately before deletion.
  @concurrent
  func removeRetiredDirectories(_ names: [String]) async throws -> Int {
    guard !names.isEmpty else { return 0 }
    let manager = FileManager.default
    try rejectSymlink(root)
    var removed = 0
    for name in names {
      let directory = try retiredDirectoryURL(named: name)
      guard try Self.isValidNamespaceDirectory(directory) else { continue }
      if try Self.removeItemIgnoringMissing(directory, manager: manager) {
        removed += 1
      }
    }
    return removed
  }

  enum SweepCandidateKind: Sendable {
    case regularFile
    case directory
  }

  struct SweepCandidate: Sendable {
    let namespace: String
    let name: String
    let blob: MediaBlobIdentity?
    let kind: SweepCandidateKind

    fileprivate init(
      namespace: String, name: String, blob: MediaBlobIdentity?, kind: SweepCandidateKind
    ) {
      self.namespace = namespace
      self.name = name
      self.blob = blob
      self.kind = kind
    }
  }

  private static let blobSuffix = ".blob"
  private static let stagingDirectoryPrefix = ".staging-"
  private static let blobFilenameUTF8Count = 64 + blobSuffix.utf8.count
  private static let sweepCancellationCheckInterval = 256

  private static func isMissingFileError(_ error: any Error) -> Bool {
    if let cocoa = error as? CocoaError {
      return cocoa.code == .fileNoSuchFile || cocoa.code == .fileReadNoSuchFile
    }
    if let posix = error as? POSIXError {
      return posix.code == .ENOENT
    }
    return false
  }

  private static func removeItemIgnoringMissing(_ url: URL, manager: FileManager) throws -> Bool {
    do {
      try manager.removeItem(at: url)
      return true
    } catch {
      if isMissingFileError(error) { return false }
      throw error
    }
  }

  private static func sweepCandidate(
    for name: String, namespace: String, references: Set<MediaBlobIdentity>
  ) -> SweepCandidate? {
    if name.utf8.count == blobFilenameUTF8Count, name.hasSuffix(blobSuffix) {
      let hash = String(name.dropLast(blobSuffix.count))
      let blob = MediaBlobIdentity(namespace: namespace, hash: hash)
      // The common case is a referenced file. Only possible orphans need path validation.
      guard !references.contains(blob), validDigest(hash) else { return nil }
      return SweepCandidate(namespace: namespace, name: name, blob: blob, kind: .regularFile)
    }
    if name.hasPrefix(temporaryPrefix), name.hasSuffix(temporarySuffix) {
      let rawUUID = name.dropFirst(temporaryPrefix.count).dropLast(temporarySuffix.count)
      guard UUID(uuidString: String(rawUUID)) != nil else { return nil }
      return SweepCandidate(namespace: namespace, name: name, blob: nil, kind: .regularFile)
    }
    // Staging directories were left behind by interrupted writes of earlier builds.
    if name.hasPrefix(stagingDirectoryPrefix) {
      let rawUUID = name.dropFirst(stagingDirectoryPrefix.count)
      guard UUID(uuidString: String(rawUUID)) != nil else { return nil }
      return SweepCandidate(namespace: namespace, name: name, blob: nil, kind: .directory)
    }
    return nil
  }

  private static func isValidNamespaceDirectory(_ directory: URL) throws -> Bool {
    do {
      let values = try directory.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
      return values.isSymbolicLink != true && values.isDirectory == true
    } catch {
      if isMissingFileError(error) { return false }
      throw error
    }
  }

  private static func isEligibleForSweep(
    _ candidate: SweepCandidate, at file: URL, now: Date, grace: TimeInterval
  ) throws -> Bool {
    let values: URLResourceValues
    do {
      values = try file.resourceValues(forKeys: [
        .isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .contentModificationDateKey,
      ])
    } catch {
      if isMissingFileError(error) { return false }
      throw error
    }
    guard values.isSymbolicLink != true, let modified = values.contentModificationDate,
      now.timeIntervalSince(modified) >= grace
    else { return false }
    return switch candidate.kind {
    case .regularFile: values.isRegularFile == true
    case .directory: values.isDirectory == true
    }
  }

  struct SweepWork: Sendable {
    let candidates: [SweepCandidate]
    let retiredDirectories: [String]
  }

  /// Read filenames off the writer's executor. A concurrent store can claim an orphan
  /// before deletion, so removal must check the live budget and file metadata again.
  @concurrent
  func findSweepWork(
    references: Set<MediaBlobIdentity>, now: Date, grace: TimeInterval
  ) async throws -> SweepWork {
    try Task.checkCancellation()
    try rejectSymlink(root)
    var candidates: [SweepCandidate] = []
    var retiredDirectories: [String] = []
    for entry in try entries(root) {
      try Task.checkCancellation()
      if Self.isRetiredDirectoryName(entry) {
        let directory = try retiredDirectoryURL(named: entry)
        if try Self.isValidNamespaceDirectory(directory) {
          retiredDirectories.append(entry)
        }
        continue
      }
      guard Self.validDigest(entry) else { continue }
      let directory = root.appendingPathComponent(entry, isDirectory: false)
      guard try Self.isValidNamespaceDirectory(directory) else { continue }
      for (offset, name) in try entries(directory).enumerated() {
        if offset.isMultiple(of: Self.sweepCancellationCheckInterval) {
          try Task.checkCancellation()
        }
        guard
          let candidate = Self.sweepCandidate(
            for: name, namespace: entry, references: references)
        else { continue }
        let file = directory.appendingPathComponent(name, isDirectory: false)
        if try Self.isEligibleForSweep(candidate, at: file, now: now, grace: grace) {
          candidates.append(candidate)
        }
      }
    }
    return SweepWork(candidates: candidates, retiredDirectories: retiredDirectories)
  }

  @concurrent
  func findSweepCandidates(
    references: Set<MediaBlobIdentity>, now: Date, grace: TimeInterval
  ) async throws -> [SweepCandidate] {
    try await findSweepWork(references: references, now: now, grace: grace).candidates
  }

  /// Serially re-verifies each candidate against the latest references and filesystem boundaries
  /// before deleting it. Missing directories or files are ignored.
  func removeSweepCandidates(
    _ candidates: some Sequence<SweepCandidate>, references: Set<MediaBlobIdentity>,
    now: Date, grace: TimeInterval
  ) throws -> Int {
    let manager = FileManager.default
    try rejectSymlink(root)
    var lastNamespace: String?
    var directory: URL?
    var removed = 0
    for candidate in candidates {
      if let blob = candidate.blob, references.contains(blob) { continue }
      // Entries are grouped by namespace during enumeration. Recheck each directory
      // after yielding, including a namespace that continues from the previous batch.
      if candidate.namespace != lastNamespace {
        let url = root.appendingPathComponent(candidate.namespace, isDirectory: false)
        directory = try Self.isValidNamespaceDirectory(url) ? url : nil
        lastNamespace = candidate.namespace
      }
      guard let directory else { continue }
      let file = directory.appendingPathComponent(candidate.name, isDirectory: false)
      guard try Self.isEligibleForSweep(candidate, at: file, now: now, grace: grace) else {
        continue
      }
      if try Self.removeItemIgnoringMissing(file, manager: manager) {
        removed += 1
      }
    }
    return removed
  }

  private func rejectSymlink(_ url: URL) throws {
    let target = URL(fileURLWithPath: url.path, isDirectory: false)
    if (try? target.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
      throw MediaCacheError.unsafePath
    }
  }
}
