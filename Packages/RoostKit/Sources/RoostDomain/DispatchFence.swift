public import Foundation
public import RoostIdentity

/// Monotonic per-clock, per-session sequence barrier shared by durable write receipts
/// (such as `ListBannerReceipt` and `MutedKeywordReceipt`) to prove that a recovery read
/// started strictly after a dispatched write in the same process and session.
public struct DispatchFence: Sendable, Equatable, Hashable, Codable {
  public let clock: UUID
  public let sessionGeneration: UInt64
  public let sequence: UInt64

  public init(clock: UUID, sessionGeneration: UInt64, sequence: UInt64) {
    self.clock = clock
    self.sessionGeneration = sessionGeneration
    self.sequence = sequence
  }

  public init(_ observation: RequestObservation) {
    clock = observation.clock
    sessionGeneration = observation.owner.sessionGeneration
    sequence = observation.sequence
  }

  public func precedes(_ observation: RequestObservation) -> Bool {
    observation.clock == clock && observation.owner.sessionGeneration == sessionGeneration
      && observation.sequence > sequence
  }
}
