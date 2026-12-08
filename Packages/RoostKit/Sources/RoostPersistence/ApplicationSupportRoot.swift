import Darwin
public import Foundation

public enum ApplicationSupportRootError: Error, Sendable, Equatable {
  case cacheDirectoryForbidden
  case temporaryDirectoryForbidden
  case invalidDirectory
}

/// Type-safe root directory for durable account receipts and outbox ledgers under Application
/// Support. Compile-time separation from raw `URL` cache paths prevents durable journals from
/// accidentally landing in `Caches`, OS temporary directories, non-file URLs, device paths,
/// symlinks (including dangling leaf symlinks), or non-directory files.
public struct ApplicationSupportRoot: Sendable, Hashable {
  public let url: URL
  package let allowsTemporaryForTesting: Bool

  private init(url: URL, allowsTemporaryForTesting: Bool = false) {
    self.url = url
    self.allowsTemporaryForTesting = allowsTemporaryForTesting
  }

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.url == rhs.url
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(url)
  }

  public static func production(fileManager: FileManager = .default) throws -> Self {
    let support = try fileManager.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    return try validated(
      support.appendingPathComponent("Roost", isDirectory: true), fileManager: fileManager)
  }

  /// Validates that `url` is a local directory path (never a non-file URL, symlink, device node,
  /// or regular file) outside both the OS `Caches` directory and temporary directories before
  /// accepting it as a durable receipt root.
  public static func validated(_ url: URL, fileManager: FileManager = .default) throws -> Self {
    guard url.isFileURL, !url.path.isEmpty else {
      throw ApplicationSupportRootError.invalidDirectory
    }
    let candidate = url.standardizedFileURL.resolvingSymlinksInPath().path
    try rejectDevicePath(candidate)
    try rejectCaches(candidate, fileManager: fileManager)
    let forbiddenTempRoots = [
      fileManager.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath().path,
      "/tmp",
      "/private/tmp",
      "/var/tmp",
      "/private/var/tmp",
    ]
    for tempPath in forbiddenTempRoots {
      let normalized = tempPath.hasSuffix("/") ? String(tempPath.dropLast()) : tempPath
      if candidate == normalized || candidate.hasPrefix(normalized + "/") {
        throw ApplicationSupportRootError.temporaryDirectoryForbidden
      }
    }
    try validateLocalDirectoryPath(url, fileManager: fileManager)
    let canonical = URL(fileURLWithPath: url.standardizedFileURL.path, isDirectory: true)
    return Self(url: canonical, allowsTemporaryForTesting: false)
  }

  /// Package-scoped root constructor for isolated unit and UI test namespaces rooted in a
  /// temporary directory. Still rejects non-file URLs, device paths, leaf symlinks (including
  /// dangling symlinks), existing non-directories, and `Caches`.
  package static func temporaryForTesting(
    _ url: URL, fileManager: FileManager = .default
  ) throws -> Self {
    guard url.isFileURL, !url.path.isEmpty else {
      throw ApplicationSupportRootError.invalidDirectory
    }
    let candidate = url.standardizedFileURL.resolvingSymlinksInPath().path
    try rejectDevicePath(candidate)
    try rejectCaches(candidate, fileManager: fileManager)
    try validateLocalDirectoryPath(url, fileManager: fileManager)
    let canonical = URL(fileURLWithPath: url.standardizedFileURL.path, isDirectory: true)
    return Self(url: canonical, allowsTemporaryForTesting: true)
  }

  private static func rejectDevicePath(_ candidate: String) throws {
    if candidate == "/dev" || candidate.hasPrefix("/dev/") {
      throw ApplicationSupportRootError.invalidDirectory
    }
  }

  private static func validateLocalDirectoryPath(_ url: URL, fileManager: FileManager) throws {
    let original = url.standardizedFileURL
    // Use lstat so both live and dangling symlinks at the leaf path are rejected without following.
    var st = stat()
    if unsafe lstat(original.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
      throw ApplicationSupportRootError.invalidDirectory
    }
    var probe = original.resolvingSymlinksInPath()
    while true {
      var isDirectory: ObjCBool = false
      if unsafe fileManager.fileExists(atPath: probe.path, isDirectory: &isDirectory) {
        guard isDirectory.boolValue else {
          throw ApplicationSupportRootError.invalidDirectory
        }
        return
      }
      let parent = probe.deletingLastPathComponent()
      if parent.path == probe.path { return }
      probe = parent
    }
  }

  private static func rejectCaches(_ candidate: String, fileManager: FileManager) throws {
    if let cachesURL = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first {
      let cachesPath = cachesURL.standardizedFileURL.resolvingSymlinksInPath().path
      if candidate == cachesPath || candidate.hasPrefix(cachesPath + "/") {
        throw ApplicationSupportRootError.cacheDirectoryForbidden
      }
    }
  }
}
