import Foundation
public import Observation
public import RoostDomain

/// The Storage section of Settings: how much space saved pages and media take, and clearing them.
@MainActor @Observable
public final class CacheStorageModel {
  /// Nil while measuring or when the size cannot be read.
  public var bytes: Int? { usage?.totalBytes }
  public private(set) var usage: CacheStorageUsage?
  public private(set) var measuring = false
  public private(set) var clearing = false
  public private(set) var failed = false
  @ObservationIgnored private var measurement = UUID()
  @ObservationIgnored private let measure: @MainActor () async -> CacheStorageUsage
  @ObservationIgnored private let clearAll: @MainActor () async -> Bool
  public init(
    measure: @escaping @MainActor () async -> CacheStorageUsage,
    clear: @escaping @MainActor () async -> Bool
  ) {
    self.measure = measure
    clearAll = clear
  }
  public func refresh() async {
    guard !measuring, !clearing else { return }
    measuring = true
    let token = measurement
    let result = await measure()
    guard token == measurement, !clearing else { return }
    usage = result
    measuring = false
  }
  public func clear() async {
    guard !clearing else { return }
    clearing = true
    // An older measurement may finish after the clear's fresh read. It cannot restore stale
    // usage or interfere with a later measurement's progress state.
    measurement = UUID()
    measuring = false
    failed = false
    let cleared = await clearAll()
    failed = !cleared
    usage = await measure()
    clearing = false
  }
}
