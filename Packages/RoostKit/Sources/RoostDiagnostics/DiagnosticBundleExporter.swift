public import Foundation
import RoostIdentity
import Synchronization

public enum DiagnosticExportFailure: Error, Sendable {
  case cancelled, authenticationUnavailable, failed
}

public protocol DiagnosticExportAuthorizing: Sendable {
  func authorize() async throws
}

/// Deliberately excludes device names, stable device identifiers and account details.
public struct DiagnosticSystemInfo: Codable, Sendable {
  public enum Platform: String, Codable, Sendable { case iOS, macOS }
  public enum DeviceFamily: String, Codable, Sendable { case phone, tablet, computer, unknown }
  public let schemaVersion: Int
  public let platform: Platform
  public let deviceFamily: DeviceFamily
  public let processorCount: Int?
  public let physicalMemoryBytes: UInt64?
  public let operatingSystem: [Int]
  public let appVersion: [Int]?
  public let appBuild: [Int]?
  public let simulator: Bool
  public let testRun: Bool
  public init(
    platform: Platform, operatingSystem: [Int], appVersion: String?, appBuild: String?,
    simulator: Bool,
    deviceFamily: DeviceFamily = .unknown, processorCount: Int? = nil,
    physicalMemoryBytes: UInt64? = nil, testRun: Bool = false
  ) {
    schemaVersion = 1
    self.platform = platform
    self.deviceFamily = deviceFamily
    self.processorCount = processorCount
    self.physicalMemoryBytes = physicalMemoryBytes
    self.operatingSystem = operatingSystem
    self.appVersion = Self.components(appVersion)
    self.appBuild = Self.components(appBuild)
    self.simulator = simulator
    self.testRun = testRun
  }
  private static func components(_ version: String?) -> [Int]? {
    guard let version, !version.isEmpty, version.utf8.count <= 40 else { return nil }
    let parts = version.split(separator: ".", omittingEmptySubsequences: false)
    guard (1...4).contains(parts.count),
      parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } })
    else {
      return nil
    }
    let numbers = parts.compactMap { Int($0) }
    return numbers.count == parts.count ? numbers : nil
  }
}

/// One file of the archive as it was written, for reading before the archive is shared.
public struct DiagnosticExportEntry: Identifiable, Sendable {
  public enum Name: String, CaseIterable, Sendable {
    case system = "system.json"
    case events = "events.json"
    case metrics = "metrics.json"
  }
  /// A long report is cut for reading only; the archive always holds the whole file.
  package static let readableLimit = 256 * 1_024
  public let name: Name
  public let byteCount: Int
  public let lines: [String]
  public let truncated: Bool
  public var id: Name { name }

  package init(name: Name, data: Data, limit: Int = DiagnosticExportEntry.readableLimit) {
    self.name = name
    byteCount = data.count
    truncated = data.count > limit
    var readable = data.prefix(limit)
    // End on a whole line, so the cut never splits a value or a character.
    if truncated, let end = readable.lastIndex(of: 0x0A) { readable = readable[..<end] }
    lines = String(decoding: readable, as: UTF8.self)
      .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
  }
}

public struct DiagnosticExportFile: Identifiable, Sendable {
  public let id: UUID
  public let url: URL
  public let entries: [DiagnosticExportEntry]
  public let omittedReports: Int
  public let logsAvailable: Bool
}

/// One exporter is shared across windows. Active shares retain their files until dismissed.
public actor DiagnosticBundleExporter {
  private let archive: MetricArchive
  private let directory: URL
  private let authorization: any DiagnosticExportAuthorizing
  private let logs: any DiagnosticLogProviding
  private let info: DiagnosticSystemInfo
  private var active: Set<UUID> = []

  public init(
    archive: MetricArchive, directory: URL, authorization: any DiagnosticExportAuthorizing,
    logs: any DiagnosticLogProviding = DiagnosticLogReader(), info: DiagnosticSystemInfo
  ) {
    self.archive = archive
    self.directory = directory
    self.authorization = authorization
    self.logs = logs
    self.info = info
  }

  public func prepare() async throws -> DiagnosticExportFile {
    try await authorization.authorize()
    try Task.checkCancellation()
    let metrics: MetricExport?
    do { metrics = try await archive.export() } catch MetricArchiveError.noReports { metrics = nil }
    let logReport = await logs.read()
    try Task.checkCancellation()
    let manager = FileManager.default
    if manager.fileExists(atPath: directory.path) { try validateDirectory() }
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    try validateDirectory()
    var excluded = directory
    var flags = URLResourceValues()
    flags.isExcludedFromBackup = true
    try excluded.setResourceValues(flags)
    try cleanOrphans()
    let id = UUID()
    let staging = directory.appendingPathComponent("stage-\(id.uuidString)", isDirectory: true)
    let output = fileURL(id)
    try manager.createDirectory(at: staging, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: staging) }
    do {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
      let contents: [(name: DiagnosticExportEntry.Name, data: Data)] = [
        (.system, try encoder.encode(info)),
        (.events, try encoder.encode(logReport)),
        (
          .metrics,
          metrics?.data ?? Data(#"{"formatVersion":1,"reports":[],"omittedReports":0}"#.utf8)
        ),
      ]
      for (name, data) in contents {
        try write(data, to: staging.appendingPathComponent(name.rawValue))
      }
      let coordinator = NSFileCoordinator(filePresenter: nil)
      var coordinationError: NSError?
      let result = ZipCopyResult()
      unsafe coordinator.coordinate(
        readingItemAt: staging, options: .forUploading, error: &coordinationError
      ) { zipped in
        do {
          try FileManager.default.copyItem(at: zipped, to: output)
          result.copied.withLock { $0 = true }
        } catch {
          Diagnostics(category: .persistence).record(
            .diagnosticCopyFailed, cause: .storage)
        }
      }
      guard coordinationError == nil, result.copied.withLock({ $0 }) else {
        throw DiagnosticExportFailure.failed
      }
      #if os(iOS)
        try manager.setAttributes(
          [.protectionKey: FileProtectionType.complete], ofItemAtPath: output.path)
      #endif
      try Task.checkCancellation()
      active.insert(id)
      return DiagnosticExportFile(
        id: id, url: output,
        entries: contents.map { DiagnosticExportEntry(name: $0.name, data: $0.data) },
        omittedReports: metrics?.omittedCount ?? 0,
        logsAvailable: logReport.available)
    } catch {
      try? manager.removeItem(at: output)
      throw error
    }
  }

  public func discard(_ file: DiagnosticExportFile) {
    guard active.remove(file.id) != nil else { return }
    try? FileManager.default.removeItem(at: fileURL(file.id))
  }

  private func fileURL(_ id: UUID) -> URL {
    directory.appendingPathComponent("Roost-diagnostics-\(id.uuidString).zip")
  }
  private func validateDirectory() throws {
    let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard values.isDirectory == true, values.isSymbolicLink != true else {
      throw MetricArchiveError.unsafePath
    }
  }
  private func write(_ data: Data, to url: URL) throws {
    #if os(iOS)
      try data.write(to: url, options: [.atomic, .completeFileProtection])
    #else
      try data.write(to: url, options: [.atomic])
    #endif
  }
  private func cleanOrphans() throws {
    for file in try FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: nil)
    {
      let name = file.lastPathComponent
      let token: String
      if name.hasPrefix("stage-") {
        token = String(name.dropFirst(6))
      } else if name.hasPrefix("Roost-diagnostics-"), name.hasSuffix(".zip") {
        token = String(name.dropFirst(18).dropLast(4))
      } else {
        continue
      }
      guard let id = UUID(uuidString: token), !active.contains(id) else { continue }
      try FileManager.default.removeItem(at: file)
    }
  }
}

private final class ZipCopyResult: Sendable {
  let copied = Mutex(false)
}
