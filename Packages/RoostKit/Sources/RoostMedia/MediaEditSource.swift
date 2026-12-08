import CryptoKit
import Foundation
import RoostDomain
import RoostIdentity
import Synchronization

public enum MediaEditError: Error, Sendable, Equatable {
  case invalidSelection, sourceChanged, unsupportedSource
}

/// Bounded, cancellable source hashing shared by inspection and preparation. Only the account's
/// local regular file is accepted; a saved edit cannot silently apply to replacement bytes.
enum MediaEditSource {
  /// One file version as the file system names it: replacing or rewriting the file changes
  /// its identifier, size or modification time, so a remembered digest never covers new bytes.
  private struct Version: Hashable {
    let path: String
    let identifier: UInt64?
    let size: Int
    let modified: Date?
  }
  /// Digests of files already hashed in this process, so opening, applying and publishing an
  /// edit read a large original once instead of three times.
  private static let digests = Mutex<[Version: String]>([:])
  private static let rememberedDigests = 32

  static func digest(_ file: URL, maximumBytes: Int) throws -> String {
    try Task.checkCancellation()
    guard file.isFileURL else { throw MediaEditError.unsupportedSource }
    let values = try file.resourceValues(forKeys: [
      .isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .fileIdentifierKey,
    ])
    guard values.isRegularFile == true, let count = values.fileSize,
      count > 0, count <= maximumBytes
    else { throw MediaEditError.unsupportedSource }
    let version = Version(
      path: file.standardizedFileURL.path, identifier: values.fileIdentifier, size: count,
      modified: values.contentModificationDate)
    if let known = digests.withLock({ $0[version] }) { return known }
    let value = try hash(file, count: count, maximumBytes: maximumBytes)
    digests.withLock {
      if $0.count >= rememberedDigests { $0.removeAll() }
      $0[version] = value
    }
    return value
  }

  private static func hash(_ file: URL, count: Int, maximumBytes: Int) throws -> String {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var hash = SHA256()
    var read = 0
    while let bytes = try handle.read(upToCount: 1024 * 1024), !bytes.isEmpty {
      try Task.checkCancellation()
      read += bytes.count
      guard read <= maximumBytes else { throw MediaEditError.unsupportedSource }
      hash.update(data: bytes)
    }
    guard read == count else { throw MediaEditError.sourceChanged }
    return hash.finalize().lowercaseHex
  }

  static func validate(_ edit: DraftMediaEdit, file: URL, mediaType: String, maximumBytes: Int)
    throws
  {
    guard edit.isValid(for: mediaType) else { throw MediaEditError.invalidSelection }
    guard try digest(file, maximumBytes: maximumBytes) == edit.sourceSHA256 else {
      throw MediaEditError.sourceChanged
    }
  }
}
