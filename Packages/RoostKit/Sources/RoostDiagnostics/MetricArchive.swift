import Darwin
public import Foundation
import RoostIdentity

public enum MetricArchiveError: Error, Sendable {
  case invalidCapacity, invalidPayload, unsafePath, unreadable, tooLarge, noReports
}

public actor MetricArchive {
  private let directory: URL
  private let capacity: Int

  public init(directory: URL) {
    self.directory = directory
    self.capacity = 30
  }

  public init(directory: URL, capacity: Int) throws(MetricArchiveError) {
    guard capacity > 0 else { throw .invalidCapacity }
    self.directory = directory
    self.capacity = capacity
  }

  /// Payload is scrubbed before it reaches disk. Archive files never leave the device automatically.
  public func store(_ data: Data, summary: MetricSummary? = nil, now: Date = Date()) throws -> URL {
    var payload = Redactor.redact(try JSONValue.parse(data))
    if let summary {
      guard case .object(var object) = payload else { throw MetricArchiveError.invalidPayload }
      object["roostMetricsV1"] = try JSONDecoder().decode(
        JSONValue.self, from: JSONEncoder().encode(summary))
      payload = .object(object)
    } else if case .object(var object) = payload {
      // Only a typed summary supplied by this app may populate the reserved namespace.
      object.removeValue(forKey: "roostMetricsV1")
      payload = .object(object)
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let sanitized = try encoder.encode(payload)
    let manager = FileManager.default
    if manager.fileExists(atPath: directory.path) { try checkDirectory() }
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    try checkDirectory()
    var root = directory
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try root.setResourceValues(values)
    let timestamp = now.formatted(
      .iso8601.year().month().day().time(includingFractionalSeconds: true))
    let file = directory.appendingPathComponent("metric-\(timestamp)-\(UUID().uuidString).json")
    #if os(iOS)
      try sanitized.write(to: file, options: [.atomic, .completeFileProtection])
    #else
      try sanitized.write(to: file, options: [.atomic])
    #endif
    let existing = try files()
    for old in existing.prefix(max(0, existing.count - capacity)) {
      try manager.removeItem(at: old)
    }
    return file
  }

  /// Old archives have no summary. Unknown schemas or corrupt summaries are explicit errors.
  public nonisolated static func summary(in data: Data) throws -> MetricSummary? {
    let payload = try JSONValue.parse(data)
    guard let value = payload.at(["roostMetricsV1"]) else { return nil }
    return try JSONDecoder().decode(MetricSummary.self, from: JSONEncoder().encode(value))
  }

  public func files() throws -> [URL] {
    guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
    try checkDirectory()
    return try FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
    )
    .filter {
      guard $0.lastPathComponent.hasPrefix("metric-"), $0.pathExtension == "json",
        let values = try? $0.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
      else { return false }
      return values.isRegularFile == true && values.isSymbolicLink != true
    }
    .sorted { $0.lastPathComponent < $1.lastPathComponent }
  }

  /// The same actor owns writing, reading and retention. Corrupt reports do not hide good ones.
  public func reports() throws -> [MetricReport] {
    try files().suffix(capacity).reversed().map { file in
      let date = try? file.resourceValues(forKeys: [.contentModificationDateKey])
        .contentModificationDate
      do {
        let data = try readBounded(file)
        _ = try JSONValue.parse(data)
        do {
          let summary = try Self.summary(in: data)
          return MetricReport(
            id: file.lastPathComponent, archivedAt: date, summary: summary,
            status: summary == nil ? .legacy : .summarized)
        } catch {
          return MetricReport(
            id: file.lastPathComponent, archivedAt: date, summary: nil,
            status: .unsupportedSummary)
        }
      } catch {
        return MetricReport(
          id: file.lastPathComponent, archivedAt: date, summary: nil,
          status: .unreadable)
      }
    }
  }

  /// Exports only owned, readable report files. Data is scrubbed again, including older files
  /// written by a previous app version. No caller-supplied path is opened.
  public func export(now: Date = Date()) throws -> MetricExport {
    var reports: [JSONValue] = []
    var omitted = 0
    var bytes = 0
    for file in try files().suffix(capacity).reversed() {
      do {
        let data = try readBounded(file)
        guard bytes + data.count <= 16 * 1_024 * 1_024 else {
          omitted += 1
          continue
        }
        let value = try JSONValue.parse(data)
        reports.append(Redactor.redact(value))
        bytes += data.count
      } catch { omitted += 1 }
    }
    guard !reports.isEmpty || omitted > 0 else { throw MetricArchiveError.noReports }
    let object: JSONValue = .object([
      "formatVersion": .integer(1), "exportedAt": .number(now.timeIntervalSince1970),
      "reports": .array(reports), "omittedReports": .integer(Int64(omitted)),
    ])
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
    return MetricExport(
      data: try encoder.encode(object), reportCount: reports.count, omittedCount: omitted)
  }

  private func checkDirectory() throws {
    let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard values.isDirectory == true, values.isSymbolicLink != true else {
      throw MetricArchiveError.unsafePath
    }
  }

  private func readBounded(_ file: URL) throws -> Data {
    let descriptor = unsafe open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard descriptor >= 0 else { throw MetricArchiveError.unreadable }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    var attributes = stat()
    guard unsafe fstat(descriptor, &attributes) == 0,
      attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
    else { throw MetricArchiveError.unsafePath }
    let limit = 4 * 1_024 * 1_024
    guard attributes.st_size <= limit else { throw MetricArchiveError.tooLarge }
    var data = Data()
    while let chunk = try handle.read(upToCount: min(64 * 1_024, limit + 1 - data.count)),
      !chunk.isEmpty
    {
      data.append(chunk)
      guard data.count <= limit else { throw MetricArchiveError.tooLarge }
    }
    return data
  }
}
