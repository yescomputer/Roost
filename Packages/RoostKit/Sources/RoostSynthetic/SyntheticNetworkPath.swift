#if DEBUG
  public import RoostAppleBridges
  import Foundation
  import Network
  import RoostDomain
  import Synchronization
  import RoostPlatform
  /// UI tests only: a network that is gone when the app starts and returns a while after the
  /// first read fails for it, long enough for a test to see the page without it.
  /// `SyntheticTimelineDataSource` asks it whether reads can pass.
  public nonisolated final class SyntheticNetworkDrop: NetworkPathObserving, Sendable {
    private struct State {
      var online = false
      var restoring = false
      var listeners: [UUID: AsyncStream<NetworkPathReading>.Continuation] = [:]
    }
    private let state = Mutex(State())
    private let delay: Duration
    public init(restoresAfter delay: Duration = .seconds(12)) { self.delay = delay }

    public var isOnline: Bool { state.withLock { $0.online } }

    /// A read failed for the missing network: the path returns once, after the delay.
    public func readFailed() {
      let start = state.withLock { state -> Bool in
        guard !state.online, !state.restoring else { return false }
        state.restoring = true
        return true
      }
      guard start else { return }
      Task { [delay] in
        try? await Task.sleep(for: delay)
        let listeners = self.state.withLock { state in
          state.online = true
          return Array(state.listeners.values)
        }
        for listener in listeners { listener.yield(Self.reading(online: true)) }
      }
    }

    public func readings() -> AsyncStream<NetworkPathReading> {
      let (stream, continuation) = AsyncStream<NetworkPathReading>.makeStream(
        bufferingPolicy: .bufferingNewest(1))
      let id = UUID()
      let online = state.withLock { state in
        state.listeners[id] = continuation
        return state.online
      }
      continuation.yield(Self.reading(online: online))
      continuation.onTermination = { [weak self] _ in
        self?.state.withLock { _ = $0.listeners.removeValue(forKey: id) }
      }
      return stream
    }

    private static func reading(online: Bool) -> NetworkPathReading {
      NetworkPathReading(isSatisfied: online, isExpensive: false, isConstrained: false)
    }
  }
#endif
