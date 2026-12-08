public import Foundation

public enum MultipartFileError: Error, Sendable, Equatable {
  case invalidFile, tooLarge, sourceChanged
}

/// The creator removes this file only after the awaited request has terminated. No credentials
/// or request headers are persisted in the body file.
public struct MultipartFileBody: Sendable {
  public let file: URL
  public let contentType: String
  public let byteCount: Int
  public let payloadRange: Range<Int>

  public func payloadBytesSent(bodyBytes: Int64) -> Int {
    guard bodyBytes > Int64(payloadRange.lowerBound) else { return 0 }
    return Int(min(Int64(payloadRange.count), bodyBytes - Int64(payloadRange.lowerBound)))
  }

  /// One file part, read and written in bounded chunks. The source is never modified.
  public static func prepare(
    source: URL, directory: URL, name: String, filename: String, contentType: String,
    boundary: String, maximumSourceBytes: Int = 4 * 1024 * 1024, chunkBytes: Int = 64 * 1024
  ) throws -> Self {
    guard source.isFileURL, directory.isFileURL, maximumSourceBytes > 0,
      (1...1024 * 1024).contains(chunkBytes)
    else { throw MultipartFileError.invalidFile }
    let values = try source.resourceValues(forKeys: [
      .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
    ])
    guard values.isRegularFile == true, values.isSymbolicLink != true,
      let expected = values.fileSize, expected > 0
    else { throw MultipartFileError.invalidFile }
    guard expected <= maximumSourceBytes else { throw MultipartFileError.tooLarge }
    let empty = try MultipartEncoder.encode(
      [MultipartPart(name: name, filename: filename, contentType: contentType, data: Data())],
      boundary: boundary)
    let footer = Data("\r\n--\(boundary)--\r\n".utf8)
    let header = empty.dropLast(footer.count)
    guard expected <= Int.max - header.count - footer.count else {
      throw MultipartFileError.tooLarge
    }
    try Task.checkCancellation()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appendingPathComponent(UUID().uuidString + ".multipart")
    var complete = false
    defer { if !complete { try? FileManager.default.removeItem(at: file) } }
    guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
      throw MultipartFileError.invalidFile
    }
    #if os(iOS)
      try FileManager.default.setAttributes(
        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
        ofItemAtPath: file.path)
    #endif
    let input = try FileHandle(forReadingFrom: source)
    defer { try? input.close() }
    let output = try FileHandle(forWritingTo: file)
    defer { try? output.close() }
    try output.write(contentsOf: header)
    // The body is a disposable request file, removed once its request ends: no flush to disk.
    // Callers use a fresh random boundary per body, so the payload is not scanned for it.
    var count = 0
    while let chunk = try input.read(upToCount: chunkBytes), !chunk.isEmpty {
      try Task.checkCancellation()
      guard chunk.count <= expected - count else { throw MultipartFileError.sourceChanged }
      try output.write(contentsOf: chunk)
      count += chunk.count
    }
    guard count == expected else { throw MultipartFileError.sourceChanged }
    try Task.checkCancellation()
    try output.write(contentsOf: footer)
    complete = true
    return Self(
      file: file, contentType: "multipart/form-data; boundary=\(boundary)",
      byteCount: header.count + count + footer.count,
      payloadRange: header.count..<(header.count + count))
  }
}
