import Foundation
import Network
public import RoostDomain
import RoostIdentity
import Synchronization

/// One report of the device's network path. It says nothing about a host or an address: name
/// resolution and its cache stay with the system (plan §5.2), so a new report is the only signal
/// that a read which found no path might now succeed.
public nonisolated struct NetworkPathReading: Sendable, Equatable {
  public let isSatisfied: Bool
  public let isExpensive: Bool
  public let isConstrained: Bool
  public let connection: MediaConnection
  public init(
    isSatisfied: Bool, isExpensive: Bool, isConstrained: Bool,
    connection: MediaConnection = .unknown
  ) {
    self.isSatisfied = isSatisfied
    self.isExpensive = isExpensive
    self.isConstrained = isConstrained
    self.connection = connection
  }
}

public nonisolated protocol NetworkPathObserving: Sendable {
  /// Path reports from now on, starting with the current path. The stream ends when its
  /// consumer stops listening.
  func readings() -> AsyncStream<NetworkPathReading>
}

/// The system path monitor. Every report counts as a change, including a switch between two
/// interfaces with the same properties, since routes and resolvers may differ between them.
public nonisolated struct SystemNetworkPaths: NetworkPathObserving {
  public init() {}
  public func readings() -> AsyncStream<NetworkPathReading> {
    let (stream, continuation) = AsyncStream<NetworkPathReading>.makeStream(
      bufferingPolicy: .bufferingNewest(1))
    let monitor = NWPathMonitor()
    monitor.pathUpdateHandler = { path in
      continuation.yield(
        NetworkPathReading(
          isSatisfied: path.status == .satisfied, isExpensive: path.isExpensive,
          isConstrained: path.isConstrained,
          connection: path.usesInterfaceType(.wifi)
            ? .wifi
            : path.usesInterfaceType(.cellular)
              ? .cellular
              : path.usesInterfaceType(.wiredEthernet) ? .wired : .other))
    }
    continuation.onTermination = { _ in monitor.cancel() }
    monitor.start(queue: DispatchQueue(label: RoostAppIdentity.namespace + ".network.path"))
    return stream
  }
}
