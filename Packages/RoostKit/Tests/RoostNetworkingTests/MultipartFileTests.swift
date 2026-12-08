import Foundation
import Testing

@testable import RoostNetworking

struct MultipartFileTests {
  #if os(iOS)
    #if targetEnvironment(simulator)
      @Test(.disabled("Requires physical iOS file protection attributes; Simulator omits the key"))
    #else
      @Test
    #endif
    func multipartOutputReceivesProtectionWithoutChangingTheSource() throws {
      let root = try directory()
      defer { try? FileManager.default.removeItem(at: root) }
      try FileManager.default.setAttributes(
        [.protectionKey: FileProtectionType.none], ofItemAtPath: root.path)
      let source = root.appendingPathComponent("source.bin")
      let bytes = Data("synthetic-upload".utf8)
      try bytes.write(to: source)
      try FileManager.default.setAttributes(
        [.protectionKey: FileProtectionType.none], ofItemAtPath: source.path)
      let body = try prepare(source, in: root)
      #expect(
        try FileManager.default.attributesOfItem(atPath: body.file.path)[.protectionKey]
          as? String == FileProtectionType.completeUntilFirstUserAuthentication.rawValue)
      #expect(
        try FileManager.default.attributesOfItem(atPath: source.path)[.protectionKey]
          as? String == FileProtectionType.none.rawValue)
      #expect(try Data(contentsOf: source) == bytes)
    }
  #endif

  private func directory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "multipart-tests-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  private func prepare(
    _ source: URL, in directory: URL, boundary: String = "synthetic-boundary",
    name: String = "media", filename: String = "blob",
    contentType: String = "application/octet-stream",
    maximumSourceBytes: Int = 4 * 1024 * 1024, chunkBytes: Int = 64 * 1024
  ) throws -> MultipartFileBody {
    try MultipartFileBody.prepare(
      source: source, directory: directory, name: name, filename: filename,
      contentType: contentType, boundary: boundary, maximumSourceBytes: maximumSourceBytes,
      chunkBytes: chunkBytes)
  }

  private func files(in directory: URL) throws -> [String] {
    guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
    return try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
  }

  @Test func byteProgressExcludesHeadersAndClosingBoundary() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("segment")
    try Data("1234567890".utf8).write(to: source)
    let body = try prepare(source, in: root)
    let bytes = try Data(contentsOf: body.file)
    let start = try #require(bytes.range(of: Data("1234567890".utf8))).lowerBound
    #expect(body.payloadRange == start..<(start + 10))
    let counts: [Int64] = [
      .min, 0, Int64(start), Int64(start + 3), Int64(start + 10), Int64(body.byteCount), .max,
    ]
    #expect(counts.map { body.payloadBytesSent(bodyBytes: $0) } == [0, 0, 0, 3, 10, 10, 10])
  }

  @Test(arguments: [1, 65_535, 65_536, 65_537, 4 * 1024 * 1024])
  func streamedBodyExactlyMatchesInMemoryEncoding(byteCount: Int) throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("segment")
    let output = root.appendingPathComponent("output", isDirectory: true)
    // Includes NUL and all byte values; a file body must not pass through a string codec.
    let bytes = Data((0..<byteCount).map { UInt8($0 % 256) })
    try bytes.write(to: source)
    let prepared = try prepare(source, in: output)
    let expected = try MultipartEncoder.encode(
      [
        MultipartPart(
          name: "media", filename: "blob", contentType: "application/octet-stream", data: bytes)
      ],
      boundary: "synthetic-boundary")
    #expect(try Data(contentsOf: prepared.file) == expected)
    #expect(prepared.byteCount == expected.count)
    #expect(prepared.contentType == "multipart/form-data; boundary=synthetic-boundary")
    #expect(
      prepared.file.deletingLastPathComponent().standardizedFileURL == output.standardizedFileURL)
    #expect(try Data(contentsOf: source) == bytes)
    #expect(try files(in: output) == [prepared.file.lastPathComponent])
  }

  @Test(arguments: [1, 3, 64 * 1024, 1024 * 1024])
  func chunkSizesDoNotChangeFraming(chunkBytes: Int) throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("segment")
    let bytes = Data("binary\u{0}\r\n--almost-a-boundary\r\n".utf8)
    try bytes.write(to: source)
    let prepared = try prepare(source, in: root, chunkBytes: chunkBytes)
    let expected = try MultipartEncoder.encode(
      [
        MultipartPart(
          name: "media", filename: "blob", contentType: "application/octet-stream", data: bytes)
      ],
      boundary: "synthetic-boundary")
    #expect(try Data(contentsOf: prepared.file) == expected)
  }

  private enum HeaderField: CaseIterable, Sendable { case name, filename, contentType }
  @Test(
    arguments: HeaderField.allCases,
    ["", "bad\r\nInjected: value", "bad\"quote", "bad\\escape", "bad\u{7f}"])
  private func invalidPartHeadersNeverCreateAFile(field: HeaderField, value: String) throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("segment")
    try Data([1]).write(to: source)
    let output = root.appendingPathComponent("output", isDirectory: true)
    #expect(throws: RoostNetworking.EncodingError.self) {
      try prepare(
        source, in: output, name: field == .name ? value : "media",
        filename: field == .filename ? value : "blob",
        contentType: field == .contentType ? value : "application/octet-stream")
    }
    #expect(!FileManager.default.fileExists(atPath: output.path))
  }

  @Test(
    arguments: [
      "", "bad boundary", "bad\r\nHeader", "bad\"quote", String(repeating: "b", count: 71),
    ])
  func invalidBoundariesNeverCreateAFile(boundary: String) throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("segment")
    try Data([1]).write(to: source)
    let output = root.appendingPathComponent("output", isDirectory: true)
    #expect(throws: RoostNetworking.EncodingError.self) {
      try prepare(source, in: output, boundary: boundary)
    }
    #expect(!FileManager.default.fileExists(atPath: output.path))
  }

  private enum BadSource: CaseIterable, Sendable { case remote, missing, directory, empty, symlink }
  @Test(arguments: BadSource.allCases)
  private func onlyNonemptyRegularLocalFilesAreAccepted(kind: BadSource) throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let ordinary = root.appendingPathComponent("ordinary")
    try Data([1]).write(to: ordinary)
    let source: URL
    switch kind {
    case .remote: source = try #require(URL(string: "https://fixture.invalid/segment"))
    case .missing: source = root.appendingPathComponent("missing")
    case .directory: source = root
    case .empty:
      source = root.appendingPathComponent("empty")
      try Data().write(to: source)
    case .symlink:
      source = root.appendingPathComponent("link")
      try FileManager.default.createSymbolicLink(at: source, withDestinationURL: ordinary)
    }
    let output = root.appendingPathComponent("output", isDirectory: true)
    #expect(throws: (any Error).self) { try prepare(source, in: output) }
    #expect(!FileManager.default.fileExists(atPath: output.path))
    #expect(try Data(contentsOf: ordinary) == Data([1]))
  }

  @Test func sourceSizeLimitIsExactAndDoesNotLeaveOutput() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("segment")
    try Data(repeating: 1, count: 17).write(to: source)
    let output = root.appendingPathComponent("output", isDirectory: true)
    #expect(throws: MultipartFileError.tooLarge) {
      try prepare(source, in: output, maximumSourceBytes: 16)
    }
    #expect(!FileManager.default.fileExists(atPath: output.path))
    let prepared = try prepare(source, in: output, maximumSourceBytes: 17)
    #expect(prepared.byteCount > 17)
    try FileManager.default.removeItem(at: prepared.file)
    #expect(try files(in: output).isEmpty)
    #expect(try Data(contentsOf: source) == Data(repeating: 1, count: 17))
  }

  private enum BadLimit: CaseIterable, Sendable {
    case zeroSource, negativeSource, zeroChunk, negativeChunk, largeChunk
  }
  @Test(arguments: BadLimit.allCases)
  private func invalidWriterLimitsFailBeforeOutput(kind: BadLimit) throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("segment")
    try Data([1]).write(to: source)
    let output = root.appendingPathComponent("output", isDirectory: true)
    let maximumSourceBytes = kind == .zeroSource ? 0 : (kind == .negativeSource ? -1 : 16)
    let chunkBytes: Int
    switch kind {
    case .zeroChunk: chunkBytes = 0
    case .negativeChunk: chunkBytes = -1
    case .largeChunk: chunkBytes = 1_048_577
    case .zeroSource, .negativeSource: chunkBytes = 16
    }
    #expect(throws: MultipartFileError.invalidFile) {
      try prepare(
        source, in: output, maximumSourceBytes: maximumSourceBytes, chunkBytes: chunkBytes)
    }
    #expect(!FileManager.default.fileExists(atPath: output.path))
  }

  @Test func invalidDestinationNeverModifiesSourceOrExistingFiles() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("segment")
    let blocked = root.appendingPathComponent("blocked")
    try Data([1, 2, 3]).write(to: source)
    try Data("existing".utf8).write(to: blocked)
    #expect(throws: (any Error).self) { try prepare(source, in: blocked) }
    #expect(throws: MultipartFileError.invalidFile) {
      try prepare(source, in: #require(URL(string: "https://fixture.invalid/output")))
    }
    #expect(try files(in: root) == ["blocked", "segment"])
    #expect(try Data(contentsOf: source) == Data([1, 2, 3]))
    #expect(try Data(contentsOf: blocked) == Data("existing".utf8))
  }

  @Test func cancellationBeforeWritingLeavesNoMultipartFile() async throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("segment")
    let output = root.appendingPathComponent("output", isDirectory: true)
    try Data(repeating: 1, count: 65_537).write(to: source)
    let task = Task {
      unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
      return try prepare(source, in: output)
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(!FileManager.default.fileExists(atPath: output.path))
    #expect(try Data(contentsOf: source).count == 65_537)
  }

  @Test func successfulBodiesHaveDistinctCallerOwnedFiles() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("segment")
    try Data([1, 2]).write(to: source)
    let first = try prepare(source, in: root)
    let second = try prepare(source, in: root)
    #expect(first.file != second.file)
    #expect(try Data(contentsOf: first.file) == Data(contentsOf: second.file))
    try FileManager.default.removeItem(at: first.file)
    #expect(FileManager.default.fileExists(atPath: second.file.path))
    #expect(try Data(contentsOf: source) == Data([1, 2]))
  }
}
