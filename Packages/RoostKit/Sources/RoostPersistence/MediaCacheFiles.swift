import Foundation
import RoostIdentity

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
  func removeNamespace(_ namespace: String) throws {
    guard Self.validDigest(namespace) else { throw MediaCacheError.corruptIndex }
    let directory = root.appendingPathComponent(namespace, isDirectory: true)
    try rejectSymlink(root)
    try rejectSymlink(directory)
    if FileManager.default.fileExists(atPath: directory.path) {
      try FileManager.default.removeItem(at: directory)
    }
  }

  /// Removes namespace directories outside `retained`; other entries are left alone.
  func retainNamespaces(_ retained: Set<String>) throws {
    let manager = FileManager.default
    try rejectSymlink(root)
    guard manager.fileExists(atPath: root.path) else { return }
    for directory in try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
    where Self.validDigest(directory.lastPathComponent)
      && !retained.contains(directory.lastPathComponent)
    {
      try removeNamespace(directory.lastPathComponent)
    }
  }

  func sweep(references: Set<String>, now: Date, grace: TimeInterval) throws -> Int {
    let manager = FileManager.default
    try rejectSymlink(root)
    guard manager.fileExists(atPath: root.path) else { return 0 }
    var removed = 0
    for directory in try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
      guard Self.validDigest(directory.lastPathComponent) else { continue }
      let dirValues = try directory.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
      guard dirValues.isSymbolicLink != true, dirValues.isDirectory == true else { continue }
      for file in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
        let values = try file.resourceValues(forKeys: [
          .isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .contentModificationDateKey,
        ])
        guard values.isSymbolicLink != true, let modified = values.contentModificationDate,
          now.timeIntervalSince(modified) >= grace
        else { continue }
        let blob = file.deletingPathExtension().lastPathComponent
        let reference = directory.lastPathComponent + "/" + blob
        let ownedBlob =
          file.pathExtension == "blob" && Self.validDigest(blob) && values.isRegularFile == true
          && !references.contains(reference)
        let name = file.lastPathComponent
        let orphanStage =
          name.hasPrefix(Self.temporaryPrefix) && name.hasSuffix(Self.temporarySuffix)
          && UUID(
            uuidString: String(
              name.dropFirst(Self.temporaryPrefix.count).dropLast(Self.temporarySuffix.count)))
            != nil
          && values.isRegularFile == true
        // Staging directories were left behind by interrupted writes of earlier builds.
        let orphanDirectory =
          name.hasPrefix(".staging-")
          && UUID(uuidString: String(name.dropFirst(".staging-".count))) != nil
          && values.isDirectory == true
        if ownedBlob || orphanStage || orphanDirectory {
          try manager.removeItem(at: file)
          removed += 1
        }
      }
    }
    return removed
  }
  private func rejectSymlink(_ url: URL) throws {
    if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
      throw MediaCacheError.unsafePath
    }
  }
}
