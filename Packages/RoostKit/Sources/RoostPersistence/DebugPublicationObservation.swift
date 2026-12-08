#if DEBUG
  public import RoostDomain
  public import RoostIdentity

  /// Optional local acceptance evidence, emitted only after the durable write succeeds.
  /// No observer is installed in ordinary development or in Release.
  public enum DebugPublicationEvent: Sendable {
    case acknowledged(DraftPublicationReceipt, PostIdentity)
    case completed(DraftPublicationReceipt)
    case threadConfirmed(ThreadPostConfirmation, AccountRef)
  }
  public typealias DebugPublicationObserver = @Sendable (DebugPublicationEvent) async throws -> Void
#endif
