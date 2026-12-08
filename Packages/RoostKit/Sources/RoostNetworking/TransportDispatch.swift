#if DEBUG
  public import Foundation
  import RoostContracts
  import RoostIdentity

  /// These transports report their backend handoff, including failed or cancelled attempts.
  /// Lazy wrappers resolve their backend before forwarding this task-local signal.
  public protocol DebugTransportDispatchReporting: HTTPTransport {}

  public enum DebugTransportDispatch {
    @TaskLocal public static var onTransportDispatch: (@Sendable () -> Void)?
    @TaskLocal public static var leaseGeneration: DebugLeaseGeneration?
    @TaskLocal public static var validatesResponse = false
  }

  /// The actual production decoder has run. A probe can also require that every partial error
  /// belongs to this endpoint's registered tolerance. No request or response body is retained.
  public struct DebugResponseDecision: Sendable {
    public let contractID: String
    public let endpointURL: URL
    public let error: ErrorEnvelope
    public let responseLength: Int
    public let decoderAccepted: Bool
    public let registeredTolerance: Bool
    public let leaseGeneration: DebugLeaseGeneration?
    public let liveRunPermit: UUID?
    public var allowsContinuation: Bool { decoderAccepted && registeredTolerance }
    init(
      endpoint: PipelineEndpoint, response: NetworkResponse, error: ErrorEnvelope,
      decoderAccepted: Bool, lease: RequestLease?
    ) {
      self.contractID = endpoint.key.contractID
      self.endpointURL = endpoint.baseURL
      self.error = error
      self.responseLength = response.body.count
      self.decoderAccepted = decoderAccepted
      self.registeredTolerance = error.serviceErrors.allSatisfy { error in
        endpoint.toleratedErrors.contains { $0.matches(error) }
      }
      self.leaseGeneration = lease.map(DebugLeaseGeneration.init)
      self.liveRunPermit = response.debugLiveRunPermit
    }
  }

  /// Only generation numbers cross the diagnostic boundary; account and credential IDs do not.
  public struct DebugLeaseGeneration: Sendable, Encodable {
    public let sessionGeneration: UInt64
    public let credentialRevision: UInt64
    public let queryGeneration: UInt64
    init(_ lease: RequestLease) {
      sessionGeneration = lease.credential.account.sessionGeneration
      credentialRevision = lease.credential.revision
      queryGeneration = lease.queryGeneration
    }
  }
#endif
