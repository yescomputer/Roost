import Foundation

/// Writes files via a private staging sibling with `0600` POSIX permissions and iOS
/// `completeUntilFirstUserAuthentication` protection before atomically replacing the destination.
/// Atomic replacement prevents torn writes from corrupting the previous snapshot, though it is not
/// a physical secure-erasure guarantee. Disposable cache bodies may pass `durable: false` to skip
/// fsync, whereas confirmation journals and overlays flush synchronously.
struct AtomicCacheFile: Sendable {
  typealias StageWriter = @Sendable (Data, URL) throws -> Void
  typealias Synchronizer = @Sendable (FileHandle) throws -> Void
  let stage: StageWriter?
  private let synchronize: Synchronizer
  init(
    stage: StageWriter? = nil,
    synchronize: @escaping Synchronizer = { try $0.synchronize() }
  ) {
    self.stage = stage
    self.synchronize = synchronize
  }

  func synchronizeExisting(_ url: URL) throws {
    let file = try FileHandle(forWritingTo: url)
    defer { try? file.close() }
    try synchronize(file)
  }

  func write(
    _ data: Data, to destination: URL, durable: Bool = true,
    createDirectoryIfMissing: Bool = true,
    stagingDirectory: URL? = nil,
    checkCancellation: Bool = true,
    onExclusiveClaim: ((FileHandle) -> Void)? = nil,
    beforeStage: (() throws -> Void)? = nil,
    publishGate: ((() throws -> Void) throws -> Void)? = nil
  ) throws {
    let manager = FileManager.default
    let directory = destination.deletingLastPathComponent()
    let stagingParent = stagingDirectory ?? directory
    try beforeStage?()
    if createDirectoryIfMissing {
      try manager.createDirectory(at: stagingParent, withIntermediateDirectories: true)
      if stagingParent.standardizedFileURL != directory.standardizedFileURL {
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
      }
    } else if !manager.fileExists(atPath: directory.path)
      || !manager.fileExists(atPath: stagingParent.path)
    {
      return
    }
    let temporaryDirectory = stagingParent.appendingPathComponent(".staging-" + UUID().uuidString)
    try manager.createDirectory(at: temporaryDirectory, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: temporaryDirectory) }
    let temporary = temporaryDirectory.appendingPathComponent("payload")
    if let stage {
      try stage(data, temporary)
    } else {
      try Self.writeStage(data, temporary, synchronize: durable ? synchronize : nil)
    }
    if checkCancellation {
      try Task.checkCancellation()
    }
    let publish: () throws -> Void = {
      if createDirectoryIfMissing {
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
      }
      if let onExclusiveClaim {
        // Lock the inode before publishing it. Another process can see the marker as soon
        // as link succeeds, but can only reconcile it once the sender releases this handle.
        let handle = try FileHandle(forReadingFrom: temporary)
        guard flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
          throw CocoaError(.fileLocking)
        }
        guard unsafe link(temporary.path, destination.path) == 0 else {
          throw errno == EEXIST
            ? CocoaError(.fileWriteFileExists) : CocoaError(.fileWriteUnknown)
        }
        onExclusiveClaim(handle)
      } else if manager.fileExists(atPath: destination.path) {
        _ = try manager.replaceItemAt(
          destination, withItemAt: temporary, options: .usingNewMetadataOnly)
      } else {
        try manager.moveItem(at: temporary, to: destination)
      }
    }
    if let publishGate {
      try publishGate(publish)
    } else {
      try publish()
    }
  }

  static func writeStage(
    _ data: Data, _ url: URL, synchronize: Synchronizer? = { try $0.synchronize() }
  ) throws {
    let manager = FileManager.default
    var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
    #if os(iOS)
      attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
    #endif
    guard manager.createFile(atPath: url.path, contents: nil, attributes: attributes) else {
      throw CocoaError(.fileWriteUnknown)
    }
    let file = try FileHandle(forWritingTo: url)
    defer { try? file.close() }
    try file.write(contentsOf: data)
    try synchronize?(file)
  }
}
