public import Foundation
import Synchronization

/// Request initiation order, scoped to one assembly, account and session generation.
/// A response without the observed field never installs or advances this order.
public struct RequestObservation: Sendable, Equatable {
  public let clock: UUID
  public let owner: AccountRef
  public let sequence: UInt64
}

public nonisolated final class RequestObservationClock: Sendable {
  private let identity = UUID()
  private let sequences = Mutex<[AccountRef: UInt64]>([:])
  public init() {}
  public func begin(_ owner: AccountRef) throws -> RequestObservation {
    try sequences.withLock { sequences in
      let previous = sequences[owner] ?? 0
      guard previous < UInt64.max else { throw OwnershipError.superseded }
      sequences[owner] = previous + 1
      return RequestObservation(clock: identity, owner: owner, sequence: previous + 1)
    }
  }
}
