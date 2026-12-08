public import Foundation
public import RoostIdentity

public struct TimelineReadDelivery: Sendable {
  public let batch: NormalizedBatch
  public let lease: RequestLease
  public let receivedAt: Date
  public init(batch: NormalizedBatch, lease: RequestLease, receivedAt: Date) {
    self.batch = batch
    self.lease = lease
    self.receivedAt = receivedAt
  }
}
public protocol TimelineDataSource: Sendable {
  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery
  func validate(_ lease: RequestLease) async throws
  /// Called once after the delivered page was committed or rejected; the lease ends there.
  func release(_ lease: RequestLease) async
}
extension TimelineDataSource {
  public func release(_ lease: RequestLease) async {}
}
public enum TimelineReadError: Error, Sendable { case unconfigured }
