#if canImport(UIKit)
  public import RoostMedia
  import UIKit

  /// Background time from UIKit. A refused request (`.invalid`) is reported as nil, and the
  /// expiration handler both tells the task and ends the system assertion right away.
  public nonisolated struct ApplicationBackgroundHost: BackgroundExecutionHost {
    public init() {}

    public func begin(named name: String, expired: @escaping @Sendable () -> Void) async
      -> (any BackgroundAssertion)?
    {
      await MainActor.run {
        let token = BackgroundTaskToken()
        token.identifier = UIApplication.shared.beginBackgroundTask(withName: name) {
          [weak token] in
          expired()
          token?.finish()
        }
        return token.identifier == .invalid ? nil : token
      }
    }
  }

  @MainActor private final class BackgroundTaskToken: BackgroundAssertion {
    var identifier = UIBackgroundTaskIdentifier.invalid

    nonisolated func end() async { await finish() }

    func finish() {
      guard identifier != .invalid else { return }
      UIApplication.shared.endBackgroundTask(identifier)
      identifier = .invalid
    }
  }
#endif
