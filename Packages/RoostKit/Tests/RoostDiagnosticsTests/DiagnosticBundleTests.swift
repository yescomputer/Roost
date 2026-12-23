import Foundation
import RoostDiagnostics
import RoostIdentity
import Synchronization
import Testing

private struct BundleAuthorization: DiagnosticExportAuthorizing {
  let allowed: Bool
  func authorize() async throws {
    if !allowed { throw DiagnosticExportFailure.cancelled }
    try Task.checkCancellation()
  }
}

private final class BundleLogs: DiagnosticLogProviding {
  let calls = Mutex(0)
  func read() async -> DiagnosticLogReport {
    calls.withLock { $0 += 1 }
    let event = ControlledLogEvent(
      date: Date(timeIntervalSince1970: 10),
      subsystem: "yes.computer.roost", category: "ui", message: "event=applicationStarted")!
    return DiagnosticLogReport(available: true, truncated: false, events: [event])
  }
}

struct DiagnosticBundleTests {
  @Test func boundedStageAndStatusExportRejectsValuesAndPreservesLegacyJSON() throws {
    let event = try #require(
      ControlledLogEvent(
        date: Date(timeIntervalSince1970: 10), subsystem: "yes.computer.roost",
        category: "networking",
        message: "event=requestChallenged cause=challenged stage=responseEffects status=serverError"
      ))
    #expect(event.stage == .responseEffects)
    #expect(event.status == .serverError)
    let data = try JSONEncoder().encode(event)
    #expect(try JSONDecoder().decode(ControlledLogEvent.self, from: data) == event)
    for message in [
      "event=requestFailed stage=https://PRIVATE.invalid",
      "event=requestFailed status=PRIVATE-TOKEN",
      "event=requestFailed stage=transport status=503",
      "event=requestFailed stage=transport stage=committing",
      "event=requestFailed status=success cause=storage",
      "event=requestFailed stage=transport body=PRIVATE-BODY",
      "event=requestFailed stage=transport status=serverError\nPRIVATE-BODY",
    ] {
      #expect(
        ControlledLogEvent(
          date: Date(), subsystem: "yes.computer.roost", category: "networking", message: message)
          == nil)
    }
    let legacy = Data(#"{"timestamp":10,"category":"ui","event":"applicationStarted"}"#.utf8)
    let decoded = try JSONDecoder().decode(ControlledLogEvent.self, from: legacy)
    #expect(decoded.stage == nil && decoded.status == nil)
    #expect(DiagnosticHTTPStatus(200) == .success)
    #expect(DiagnosticHTTPStatus(429) == .clientError)
    #expect(DiagnosticHTTPStatus(503) == .serverError)
    #expect(DiagnosticHTTPStatus(-1) == .other)
  }

  @Test func causeFieldsAreClosedToArbitraryValuesAndLegacyEventsStillDecode() throws {
    let event = try #require(
      ControlledLogEvent(
        date: Date(timeIntervalSince1970: 10), subsystem: "yes.computer.roost",
        category: "persistence",
        message: "event=pollVoteJournalSynchronizationFailed cause=storage"))
    #expect(event.cause == .storage)
    for message in [
      "event=applicationStarted cause=PRIVATE-TOKEN",
      "event=applicationStarted cause=storage PRIVATE-BODY",
      "event=applicationStarted cause=storage cause=timeout",
      "event=applicationStarted  cause=storage",
    ] {
      #expect(
        ControlledLogEvent(
          date: Date(), subsystem: "yes.computer.roost", category: "ui", message: message) == nil)
    }
    let legacy = Data(#"{"timestamp":10,"category":"ui","event":"applicationStarted"}"#.utf8)
    #expect(try JSONDecoder().decode(ControlledLogEvent.self, from: legacy).cause == nil)
  }

  private let info = DiagnosticSystemInfo(
    platform: .iOS, operatingSystem: [18, 6, 0],
    appVersion: "1.2.3", appBuild: "4", simulator: true, deviceFamily: .phone)

  @Test func arbitraryLogMessagesAndMetadataStringsNeverEnterTheBundle() throws {
    for (subsystem, category, message) in [
      ("foreign", "ui", "event=applicationStarted"),
      ("yes.computer.roost", "foreign", "event=applicationStarted"),
      ("yes.computer.roost", "ui", "event=applicationStarted PRIVATE-BODY"),
      ("yes.computer.roost", "ui", "event=PRIVATE-TOKEN"),
    ] {
      #expect(
        ControlledLogEvent(date: Date(), subsystem: subsystem, category: category, message: message)
          == nil)
    }
    let suspicious = DiagnosticSystemInfo(
      platform: .iOS, operatingSystem: [18],
      appVersion: "PRIVATE-TEXT", appBuild: "1..2", simulator: false)
    let encoded = String(decoding: try JSONEncoder().encode(suspicious), as: UTF8.self)
    #expect(!encoded.contains("PRIVATE-TEXT"))
    #expect(suspicious.appVersion == nil && suspicious.appBuild == nil)
  }

  @Test func deniedAuthenticationDoesNotReadLogsOrCreateFiles() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let logs = BundleLogs()
    let exporter = DiagnosticBundleExporter(
      archive: MetricArchive(directory: root.appendingPathComponent("metrics")),
      directory: root.appendingPathComponent("exports"),
      authorization: BundleAuthorization(allowed: false),
      logs: logs, info: info)
    await #expect(throws: DiagnosticExportFailure.cancelled) { try await exporter.prepare() }
    #expect(logs.calls.withLock { $0 } == 0)
    #expect(!FileManager.default.fileExists(atPath: root.path))
  }

  @Test func aLongEntryIsCutAtAWholeLineForReading() {
    let data = Data("first\n第二行\nthird".utf8)
    let cut = DiagnosticExportEntry(name: .metrics, data: data, limit: 9)
    #expect(cut.lines == ["first"] && cut.truncated && cut.byteCount == data.count)
    let whole = DiagnosticExportEntry(name: .metrics, data: data, limit: data.count)
    #expect(whole.lines == ["first", "第二行", "third"] && !whole.truncated)
  }

  @Test(arguments: [false, true])
  func nativeZIPContainsTheRedactedBundleAndActiveSharesKeepTheirFiles(hasMetrics: Bool)
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = MetricArchive(directory: root.appendingPathComponent("metrics"))
    if hasMetrics {
      _ = try await archive.store(Data(#"{"text":"PRIVATE-BODY","user_id":12345,"count":7}"#.utf8))
    }
    let exporter = DiagnosticBundleExporter(
      archive: archive, directory: root.appendingPathComponent("exports"),
      authorization: BundleAuthorization(allowed: true), logs: BundleLogs(), info: info)
    let first = try await exporter.prepare()
    let second = try await exporter.prepare()
    #expect(FileManager.default.fileExists(atPath: first.url.path))
    let zipped = try Data(contentsOf: first.url)
    #expect(zipped.starts(with: [0x50, 0x4b, 0x03, 0x04]))
    for name in ["system.json", "events.json", "metrics.json"] {
      #expect(zipped.range(of: Data(name.utf8)) != nil)
    }
    #if os(macOS)
      let destination = root.appendingPathComponent("unpacked")
      let process = Process()
      process.executableURL = URL(filePath: "/usr/bin/ditto")
      process.arguments = ["-x", "-k", first.url.path, destination.path]
      try process.run()
      process.waitUntilExit()
      #expect(process.terminationStatus == 0)
      let files = try #require(
        FileManager.default.enumerator(at: destination, includingPropertiesForKeys: nil)
      )
      .compactMap { $0 as? URL }.filter { $0.pathExtension == "json" }
      #expect(
        Set(files.map(\.lastPathComponent)) == ["system.json", "events.json", "metrics.json"])
      for file in files {
        let data = try Data(contentsOf: file)
        let text = String(decoding: data, as: UTF8.self)
        // What the review page shows is what the archive holds.
        let entry = try #require(
          first.entries.first { $0.name.rawValue == file.lastPathComponent })
        #expect(entry.lines.joined(separator: "\n") == text)
        #expect(entry.byteCount == data.count && !entry.truncated)
        #expect(!text.contains("PRIVATE-BODY") && !text.contains("12345"))
        let value = try JSONDecoder().decode(JSONValue.self, from: data)
        if file.lastPathComponent == "events.json" {
          #expect(value.at(["available"]) == .bool(true))
          #expect(
            value.at(["events"])?.arrayValue?.first?.at(["event"]) == .string("applicationStarted"))
        }
        if file.lastPathComponent == "system.json" {
          #expect(value.at(["appVersion"]) == .array([.integer(1), .integer(2), .integer(3)]))
          #expect(value.at(["deviceFamily"]) == .string("phone"))
        }
      }
    #endif
    await exporter.discard(first)
    #expect(!FileManager.default.fileExists(atPath: first.url.path))
    #expect(FileManager.default.fileExists(atPath: second.url.path))
    await exporter.discard(second)
    #expect(
      try FileManager.default.contentsOfDirectory(
        atPath: second.url.deletingLastPathComponent().path
      ).isEmpty)
  }
}
