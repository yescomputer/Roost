import Foundation
import RoostDiagnostics
import RoostIdentity
import Testing

struct MetricReportTests {
  @Test func exportScrubsLegacyContentAndKeepsReadableReportsBesideBrokenOnes() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = MetricArchive(directory: root)
    let summary = try #require(
      MetricSummary(
        periodStart: Date(timeIntervalSince1970: 1), periodEnd: Date(timeIntervalSince1970: 2),
        includesMultipleAppVersions: false, cpuSeconds: 12))
    _ = try await archive.store(Data(#"{"count":3}"#.utf8), summary: summary)
    // Files from an earlier build must pass through the current redactor again at export.
    try Data(
      #"{"text":"PRIVATE-LEGACY","Cookie":"SYNTHETIC-COOKIE","user_id":12345,"count":7}"#.utf8
    )
    .write(to: root.appendingPathComponent("metric-legacy.json"))
    try Data("broken".utf8).write(to: root.appendingPathComponent("metric-broken.json"))
    try Data(#"{"roostMetricsV1":{"schemaVersion":99},"message":"PRIVATE-FUTURE"}"#.utf8)
      .write(to: root.appendingPathComponent("metric-future.json"))
    let reports = try await archive.reports()
    #expect(reports.count == 4)
    #expect(reports.filter { $0.status == .summarized }.count == 1)
    #expect(reports.filter { $0.status == .legacy }.count == 1)
    #expect(reports.filter { $0.status == .unsupportedSummary }.count == 1)
    #expect(reports.filter { $0.status == .unreadable }.count == 1)
    let export = try await archive.export()
    #expect(export.reportCount == 3 && export.omittedCount == 1)
    let text = String(decoding: export.data, as: UTF8.self)
    for secret in ["PRIVATE-LEGACY", "SYNTHETIC-COOKIE", "12345", "PRIVATE-FUTURE"] {
      #expect(!text.contains(secret))
    }
    let object = try JSONDecoder().decode(JSONValue.self, from: export.data)
    #expect(object.at(["reports"])?.arrayValue?.count == 3)
    #expect(object.at(["omittedReports"]) == .integer(1))
    #expect(
      object.at(["reports"])?.arrayValue?.contains {
        $0.at(["roostMetricsV1", "cpuSeconds"]) == .integer(12)
      } == true)
  }

  @Test func symlinksAndUnrelatedFilesAreNeverReadOrExported() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let directory = root.appendingPathComponent("reports")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let secret = root.appendingPathComponent("secret.json")
    try Data(#"{"private":"OUTSIDE"}"#.utf8).write(to: secret)
    try FileManager.default.createSymbolicLink(
      at: directory.appendingPathComponent("metric-link.json"),
      withDestinationURL: secret)
    try Data("unrelated".utf8).write(to: directory.appendingPathComponent("unrelated.json"))
    let archive = MetricArchive(directory: directory)
    #expect(try await archive.reports().isEmpty)
    await #expect(throws: MetricArchiveError.noReports) { try await archive.export() }
    let link = root.appendingPathComponent("linked-directory")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)
    let unsafe = MetricArchive(directory: link)
    await #expect(throws: MetricArchiveError.unsafePath) { try await unsafe.reports() }
    await #expect(throws: MetricArchiveError.unsafePath) { try await unsafe.store(Data("{}".utf8)) }
    #expect(try String(contentsOf: secret, encoding: .utf8).contains("OUTSIDE"))
  }

  @Test func oversizedReportsAreSkippedAndEmptyArchivesDoNotCreateExports() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = MetricArchive(directory: root)
    #expect(try await archive.reports().isEmpty)
    await #expect(throws: MetricArchiveError.noReports) { try await archive.export() }
    _ = try await archive.store(Data("{}".utf8))
    let large = root.appendingPathComponent("metric-large.json")
    FileManager.default.createFile(atPath: large.path, contents: nil)
    let handle = try FileHandle(forWritingTo: large)
    try handle.truncate(atOffset: 4 * 1_024 * 1_024 + 1)
    try handle.close()
    #expect(try await archive.reports().filter { $0.status == .unreadable }.count == 1)
    let result = try await archive.export()
    #expect(result.reportCount == 1 && result.omittedCount == 1)
  }
}
