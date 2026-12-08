import Foundation
package import RoostDomain
import RoostIdentity
import RoostNetworking
import Synchronization

/// The bit comes exclusively from this write's transport callback, including after its ACK.
package nonisolated final class PostActionDispatch: Sendable {
  private let sent = Mutex(false)
  package init() {}
  package var dispatched: Bool { sent.withLock { $0 } }
  package func mark() { sent.withLock { $0 = true } }
  package func failure<Value: Sendable & Equatable>(
    _ error: any Error, acknowledged: Bool = false
  ) -> PostActionResult<Value> {
    guard dispatched else {
      return .init(
        outcome: .notSent(PublishFailure.classifyBeforeDispatch(error)), dispatched: false,
        localRetryAfter: RequestFailure.localRetryAfter(for: error))
    }
    let codes = acknowledged ? [] : PublicationOutcome.serviceCodes(error)
    return .init(outcome: codes.isEmpty ? .unknown : .refused(codes), dispatched: true)
  }
}
