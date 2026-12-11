import Foundation
public import Observation
public import RoostAppleBridges
public import RoostMedia
import RoostPlatform
import SwiftUI

/// The device's network path as pages see it. `generation` advances with every path report, so a
/// read that found no path can tell whether the path has changed since that read started.
public nonisolated struct NetworkPathState: Sendable, Equatable {
  public let generation: UInt64
  public let isSatisfied: Bool
  public init(generation: UInt64, isSatisfied: Bool) {
    self.generation = generation
    self.isSatisfied = isSatisfied
  }
  /// Before the first report nothing is known; it counts as usable, so nothing waits on it.
  public static let unknown = NetworkPathState(generation: 0, isSatisfied: true)
}

extension EnvironmentValues {
  @Entry var networkPath: NetworkPathState = .unknown
}

@MainActor @Observable
public final class NetworkStatus {
  /// Before the first path report media is not held back: the path counts as ordinary and only
  /// Low Power Mode, which is known at once, applies.
  public private(set) var environment = MediaEnvironment(
    isExpensive: false, isConstrained: false,
    isLowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
  public private(set) var hasPath = false
  public private(set) var isSatisfied = true
  public private(set) var path = NetworkPathState.unknown
  @ObservationIgnored private var readings: Task<Void, Never>?
  @ObservationIgnored private var power: Task<Void, Never>?
  public init(paths: any NetworkPathObserving = SystemNetworkPaths()) {
    let stream = paths.readings()
    readings = Task { @MainActor [weak self] in
      for await reading in stream {
        guard !Task.isCancelled, let self else { return }
        self.update(reading)
      }
    }
    power = Task { @MainActor [weak self] in
      for await _ in NotificationCenter.default.notifications(
        named: .NSProcessInfoPowerStateDidChange
      ).map({ _ in () }) {
        guard !Task.isCancelled else { return }
        self?.refreshPower()
      }
    }
  }
  deinit {
    readings?.cancel()
    power?.cancel()
  }
  func update(_ reading: NetworkPathReading) {
    if !hasPath { hasPath = true }
    if reading.isSatisfied != isSatisfied { isSatisfied = reading.isSatisfied }
    if path.generation < .max {
      path = NetworkPathState(generation: path.generation + 1, isSatisfied: reading.isSatisfied)
    }
    let nextEnvironment = MediaEnvironment(
      isExpensive: reading.isExpensive, isConstrained: reading.isConstrained,
      isLowPower: ProcessInfo.processInfo.isLowPowerModeEnabled, connection: reading.connection,
      isConnected: reading.isSatisfied)
    if nextEnvironment != environment {
      environment = nextEnvironment
    }
  }
  public func refreshPower() {
    let nextEnvironment = MediaEnvironment(
      isExpensive: environment.isExpensive, isConstrained: environment.isConstrained,
      isLowPower: ProcessInfo.processInfo.isLowPowerModeEnabled, connection: environment.connection,
      isConnected: environment.isConnected)
    if nextEnvironment != environment {
      environment = nextEnvironment
    }
  }
}

/// Publishes `NetworkStatus.path` into the environment from its own body so the enclosing shell
/// does not re-evaluate on every path generation tick.
struct NetworkPathEnvironmentModifier: ViewModifier {
  let network: NetworkStatus

  func body(content: Content) -> some View {
    content.environment(\.networkPath, network.path)
  }
}
