public import Foundation
import OSLog
public import RoostIdentity
import Synchronization

public struct ControlledLogEvent: Codable, Sendable, Equatable {
  public let timestamp: Double
  public let category: DiagnosticCategory
  public let event: DiagnosticEvent
  public let cause: FailureCategory?
  public let stage: DiagnosticStage?
  public let status: DiagnosticHTTPStatus?

  public init(timestamp: Double, category: DiagnosticCategory, record: DiagnosticRecord) {
    self.timestamp = timestamp.isFinite ? timestamp : 0
    self.category = category
    event = record.event
    cause = record.cause
    stage = record.stage
    status = record.status
  }

  /// Retain only the exact messages emitted by Diagnostics.record, never arbitrary log text.
  public init?(date: Date, subsystem: String, category: String, message: String) {
    guard subsystem == RoostAppIdentity.namespace,
      let category = DiagnosticCategory(rawValue: category),
      let record = DiagnosticRecord(message: message),
      date.timeIntervalSince1970.isFinite
    else { return nil }
    self.init(timestamp: date.timeIntervalSince1970, category: category, record: record)
  }
}

public struct DiagnosticLogReport: Codable, Sendable, Equatable {
  public let available: Bool
  public let truncated: Bool
  public let events: [ControlledLogEvent]
  public init(available: Bool, truncated: Bool, events: [ControlledLogEvent]) {
    self.available = available
    self.truncated = truncated
    self.events = events
  }
}

/// Bounded thread-safe in-memory ring buffer of controlled diagnostic records.
/// Retains at most `capacity` (default 200) closed-vocabulary events in FIFO order, so
/// diagnostic views and bundle exports preserve recent failure categories even when OSLogStore
/// drops volatile info entries or is unavailable in the current sandbox.
public final class DiagnosticEventBuffer: Sendable {
  public static let defaultCapacity = 200
  public static let shared = DiagnosticEventBuffer()

  private struct RingState {
    var entries: [ControlledLogEvent] = []
    var next = 0
    var truncated = false
  }

  public let capacity: Int
  private let state = Mutex(RingState())

  public init(capacity: Int = DiagnosticEventBuffer.defaultCapacity) {
    self.capacity = max(1, capacity)
  }

  public func append(_ record: DiagnosticRecord, category: DiagnosticCategory, date: Date = Date())
  {
    let entry = ControlledLogEvent(
      timestamp: date.timeIntervalSince1970, category: category, record: record)
    state.withLock { ring in
      if ring.entries.count < capacity {
        ring.entries.append(entry)
      } else {
        ring.truncated = true
        ring.entries[ring.next] = entry
        ring.next = (ring.next + 1) % capacity
      }
    }
  }

  public func snapshot() -> DiagnosticLogReport {
    state.withLock { ring in
      let ordered =
        ring.next > 0
        ? Array(ring.entries[ring.next...]) + Array(ring.entries[..<ring.next])
        : ring.entries
      return DiagnosticLogReport(available: true, truncated: ring.truncated, events: ordered)
    }
  }

  public func clear() {
    state.withLock { $0 = RingState() }
  }
}

public protocol DiagnosticLogProviding: Sendable {
  func read() async -> DiagnosticLogReport
}

public actor DiagnosticLogReader: DiagnosticLogProviding {
  private let buffer: DiagnosticEventBuffer
  private let systemSource: @Sendable () throws -> (events: [ControlledLogEvent], truncated: Bool)

  public init(
    buffer: DiagnosticEventBuffer = .shared,
    systemSource: @escaping @Sendable () throws -> (events: [ControlledLogEvent], truncated: Bool) =
      DiagnosticLogReader.readSystemLogStore
  ) {
    self.buffer = buffer
    self.systemSource = systemSource
  }

  public static func merge(
    systemEvents: [ControlledLogEvent],
    systemTruncated: Bool,
    inMemory: DiagnosticLogReport,
    limit: Int = 1_000
  ) -> DiagnosticLogReport {
    var events = systemEvents
    var truncated = systemTruncated
    if events.isEmpty, !inMemory.events.isEmpty {
      return inMemory
    }
    if !inMemory.events.isEmpty {
      for item in inMemory.events {
        let alreadyRecorded = events.contains {
          $0.category == item.category && $0.event == item.event && $0.cause == item.cause
            && $0.stage == item.stage && $0.status == item.status
            && abs($0.timestamp - item.timestamp) < 0.05
        }
        if !alreadyRecorded {
          events.append(item)
        }
      }
      events.sort { $0.timestamp < $1.timestamp }
      if events.count > limit {
        truncated = true
        events = Array(events.suffix(limit))
      }
    }
    return DiagnosticLogReport(
      available: true, truncated: truncated || inMemory.truncated, events: events)
  }

  public static func readSystemLogStore() throws -> (events: [ControlledLogEvent], truncated: Bool)
  {
    let store = try OSLogStore(scope: .currentProcessIdentifier)
    let entries = try store.getEntries(
      at: store.position(date: Date().addingTimeInterval(-1_800)),
      matching: NSPredicate(format: "subsystem == %@", RoostAppIdentity.namespace))
    var events: [ControlledLogEvent] = []
    var scanned = 0
    var truncated = false
    var next = 0
    for entry in entries {
      if scanned >= 10_000 || Task.isCancelled {
        truncated = true
        break
      }
      scanned += 1
      guard let log = entry as? OSLogEntryLog,
        let event = ControlledLogEvent(
          date: log.date, subsystem: log.subsystem,
          category: log.category, message: log.composedMessage)
      else { continue }
      if events.count < 1_000 {
        events.append(event)
      } else {
        truncated = true
        events[next] = event
        next = (next + 1) % 1_000
      }
    }
    if next > 0 { events = Array(events[next...]) + Array(events[..<next]) }
    return (events, truncated)
  }

  public func read() -> DiagnosticLogReport {
    let inMemory = buffer.snapshot()
    do {
      let system = try systemSource()
      return Self.merge(
        systemEvents: system.events, systemTruncated: system.truncated, inMemory: inMemory)
    } catch {
      if !inMemory.events.isEmpty { return inMemory }
      return DiagnosticLogReport(available: false, truncated: false, events: [])
    }
  }
}
