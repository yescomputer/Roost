import Foundation
import RoostDiagnostics
import RoostIdentity
import Synchronization
import Testing

struct DiagnosticsTests {
  @Test(arguments: [DiagnosticInterval.cachePageWrite, .cacheOverlayCommit, .mediaCacheStore])
  func measuredFailureClosesItsIntervalAndRethrowsTheOriginalError(
    _ interval: DiagnosticInterval
  ) throws {
    let observations = Mutex<[DiagnosticObservation]>([])
    let diagnostics = Diagnostics(category: .persistence) {
      observation in observations.withLock { $0.append(observation) }
    }
    let failure = NSError(
      domain: NSCocoaErrorDomain, code: CocoaError.fileWriteOutOfSpace.rawValue,
      userInfo: [NSFilePathErrorKey: "/PRIVATE-PATH", NSLocalizedDescriptionKey: "PRIVATE-BODY"])
    let error = #expect(throws: (any Error).self, "Measured operation unexpectedly succeeded") {
      let _: Int = try diagnostics.measure(
        interval, failure: .cacheWriteFailed, stage: .cacheWrite
      ) { throw failure }
    }
    #expect(error.map { $0 as NSError } === failure)
    #expect(
      observations.withLock { $0 } == [
        .intervalBegan(interval),
        .event(DiagnosticRecord(event: .cacheWriteFailed, cause: .storage, stage: .cacheWrite)),
        .intervalEnded(interval),
      ])
  }

  @Test func measuredSuccessHasNoFailureEventAndKeepsItsResult() {
    let observations = Mutex<[DiagnosticObservation]>([])
    let diagnostics = Diagnostics(category: .persistence) {
      observation in observations.withLock { $0.append(observation) }
    }
    let result = diagnostics.measure(
      .mediaCacheStore, failure: .mediaCacheStoreFailed, stage: .mediaStore
    ) { 42 }
    #expect(result == 42)
    #expect(
      observations.withLock { $0 } == [
        .intervalBegan(.mediaCacheStore), .intervalEnded(.mediaCacheStore),
      ])
  }

  @Test func privateStringsNeverEnterDiagnosticPayloads() throws {
    let data = Data(
      #"{"Authorization":"Bearer SYNTHETIC","nested":{"strange_new_key":"private body","ct0":"SYNTHETIC"},"metrics":[2.5,true,"chat message"],"count":4}"#
        .utf8)
    let output = try Redactor.redact(data: data)
    let text = try #require(String(data: output, encoding: .utf8))
    #expect(!text.contains("SYNTHETIC"))
    #expect(!text.contains("private body"))
    #expect(!text.contains("chat message"))
    #expect(
      try JSONDecoder().decode(JSONValue.self, from: output)
        == .object([
          "Authorization": .string("[redacted]"),
          "nested": .object([
            "strange_new_key": .string("[redacted]"), "ct0": .string("[redacted]"),
          ]),
          "metrics": .array([.number(2.5), .bool(true), .string("[redacted]")]),
          "count": .integer(4),
        ]))
  }

  @Test func chatURLCredentialsAndPathIDsAreRemoved() throws {
    #expect(
      Redactor.redact(.object(["user_id": .integer(1234)]))
        == .object(["user_id": .string("[redacted]")]))
    let url = try #require(
      URL(string: "wss://user:secret@chat-ws.x.com/private-id/ws?token=SYNTHETIC#private"))
    #expect(Redactor.redact(url: url) == "wss://chat-ws.x.com")
    #expect(Redactor.isSensitive(key: "X-CSRF-Token"))
    #expect(Redactor.isSensitive(key: "oauth_token_secret"))
  }

  @Test func metricArchiveIsAtomicBoundedAndRejectsInvalidJSON() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = try MetricArchive(directory: root, capacity: 2)
    for index in 0..<3 {
      _ = try await archive.store(
        Data("{\"count\":\(index),\"text\":\"private\"}".utf8),
        now: Date(timeIntervalSince1970: TimeInterval(index)))
    }
    let files = try await archive.files()
    #expect(files.count == 2)
    for file in files {
      #expect(try !String(contentsOf: file, encoding: .utf8).contains("private"))
    }
    await #expect(throws: (any Error).self) { try await archive.store(Data("invalid".utf8)) }
    #expect(try await archive.files() == files)
    #expect(throws: MetricArchiveError.self) { try MetricArchive(directory: root, capacity: 0) }
  }

  @Test func boundedRingBufferWrapsAtCapacityAndPreservesClosedVocabularyOrder() async throws {
    #expect(DiagnosticEventBuffer.defaultCapacity == 200)
    let buffer = DiagnosticEventBuffer(capacity: 3)
    let base = Date(timeIntervalSince1970: 1_760_000_000)
    buffer.append(
      DiagnosticRecord(event: .cacheReadFailed, cause: .storage, stage: .cacheRead),
      category: .persistence, date: base)
    buffer.append(
      DiagnosticRecord(event: .cacheWriteFailed, cause: .storage, stage: .cacheWrite),
      category: .persistence, date: base.addingTimeInterval(1))
    buffer.append(
      DiagnosticRecord(event: .mediaLayoutLockFailed, cause: .storage, stage: .cacheWrite),
      category: .persistence, date: base.addingTimeInterval(2))
    let full = buffer.snapshot()
    #expect(full.available && !full.truncated)
    #expect(
      full.events.map(\.event) == [.cacheReadFailed, .cacheWriteFailed, .mediaLayoutLockFailed])

    buffer.append(
      DiagnosticRecord(
        event: .chatOutboxJournalSynchronizationFailed, cause: .storage, stage: .cacheWrite),
      category: .ui, date: base.addingTimeInterval(3))
    let wrapped = buffer.snapshot()
    #expect(wrapped.available && wrapped.truncated)
    #expect(
      wrapped.events.map(\.event) == [
        .cacheWriteFailed, .mediaLayoutLockFailed, .chatOutboxJournalSynchronizationFailed,
      ])

    let duplicateSystem = ControlledLogEvent(
      timestamp: base.addingTimeInterval(3).timeIntervalSince1970 + 0.02,
      category: .ui,
      record: DiagnosticRecord(
        event: .chatOutboxJournalSynchronizationFailed, cause: .storage, stage: .cacheWrite))
    let earlierSystem = ControlledLogEvent(
      timestamp: base.timeIntervalSince1970,
      category: .persistence,
      record: DiagnosticRecord(event: .cacheReadFailed, cause: .storage, stage: .cacheRead))
    let merged = DiagnosticLogReader.merge(
      systemEvents: [duplicateSystem, earlierSystem], systemTruncated: false, inMemory: wrapped,
      limit: 3)
    #expect(merged.available && merged.truncated)
    #expect(
      merged.events.map(\.event) == [
        .cacheWriteFailed, .mediaLayoutLockFailed, .chatOutboxJournalSynchronizationFailed,
      ])

    let fallback = DiagnosticLogReader.merge(
      systemEvents: [], systemTruncated: false, inMemory: wrapped)
    #expect(fallback == wrapped)

    let reader = DiagnosticLogReader(buffer: buffer) {
      ([duplicateSystem, earlierSystem], false)
    }
    let report = await reader.read()
    #expect(report.available && report.truncated)
    #expect(report.events.contains { $0.event == .chatOutboxJournalSynchronizationFailed })
    let encoded = try String(
      decoding: JSONEncoder().encode(report), as: UTF8.self)
    #expect(!encoded.contains("userID") && !encoded.contains("http"))

    let failingReader = DiagnosticLogReader(buffer: buffer) {
      throw NSError(domain: "Synthetic", code: 1)
    }
    let fallbackOnError = await failingReader.read()
    #expect(fallbackOnError == wrapped)

    let emptyFailingReader = DiagnosticLogReader(buffer: DiagnosticEventBuffer(capacity: 2)) {
      throw NSError(domain: "Synthetic", code: 1)
    }
    let unavailable = await emptyFailingReader.read()
    #expect(!unavailable.available && unavailable.events.isEmpty)
  }
}
