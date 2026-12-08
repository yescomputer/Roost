public import RoostPersistence
import Synchronization

/// The durable claim of one intent attempt, written immediately before the request is handed
/// to the transport. Whether the transport ever received it decides what a failure means.
public nonisolated final class PublicationClaim: Sendable {
  private let state = Mutex<(receipt: DraftPublicationReceipt?, dispatched: Bool)>((nil, false))
  public init() {}
  package func set(_ value: DraftPublicationReceipt) {
    state.withLock { $0.receipt = value }
  }
  public func dispatched() {
    state.withLock { $0.dispatched = true }
  }
  public var receipt: DraftPublicationReceipt? { state.withLock { $0.receipt } }
  public var wasDispatched: Bool { state.withLock { $0.dispatched } }
}
