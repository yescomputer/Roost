public import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity
import RoostPlatform

/// One successful read: what was recognized and when.
public struct ComposeCapabilitiesRecord: Sendable, Equatable {
  public let capabilities: ComposeCapabilities
  public let readAt: Date
}

/// Why the last read did not produce limits.
public enum ComposeCapabilitiesFailure: Sendable, Equatable {
  case unavailable, claimsUnrecognized, configurationUnrecognized
  case request(TimelineFailure)
}

/// The posting account's limits: never read, being read, read, or not read. Reading again and a
/// failed read keep the last trusted result beside the new state.
public enum ComposeCapabilitiesState: Sendable, Equatable {
  case neverRead
  case reading(previous: ComposeCapabilitiesRecord?)
  case read(ComposeCapabilitiesRecord)
  case failed(ComposeCapabilitiesFailure, previous: ComposeCapabilitiesRecord?)

  public var record: ComposeCapabilitiesRecord? {
    switch self {
    case .neverRead: nil
    case .reading(let previous), .failed(_, let previous): previous
    case .read(let record): record
    }
  }
  public var isReading: Bool {
    if case .reading = self { return true }
    return false
  }
  public var failure: ComposeCapabilitiesFailure? {
    if case .failed(let failure, _) = self { return failure }
    return nil
  }
}

/// The limits X recognizes for one account session, read when an editor's limits panel opens.
/// Kept in memory only: the owner never changes, a result is shown again for
/// `reuseInterval` without a request, and reads never start closer than `minimumInterval`
/// apart. Each read carries a token; a result arriving after a newer read started, after
/// `invalidate()`, or for another account is dropped.
@MainActor @Observable public final class ComposeCapabilitiesModel {
  public let owner: AccountRef?
  public private(set) var state: ComposeCapabilitiesState = .neverRead
  public private(set) var isInvalidated = false
  @ObservationIgnored private let source: (any ComposeCapabilitiesReading)?
  @ObservationIgnored private let now: () -> Date
  @ObservationIgnored private let clock: () -> ContinuousClock.Instant
  @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
  @ObservationIgnored private var generation: UInt64 = 0
  @ObservationIgnored private var lastStart: ContinuousClock.Instant?
  @ObservationIgnored private var lastSuccess: ContinuousClock.Instant?
  @ObservationIgnored private var task: Task<Void, Never>?

  /// Opening the panel again within this time shows the last result without a request.
  public static let reuseInterval: Duration = .seconds(10 * 60)
  /// Reads never start closer together than this; a refresh sooner waits for it.
  public static let minimumInterval: Duration = .seconds(5)

  public init(
    source: (any ComposeCapabilitiesReading)?, owner: AccountRef?,
    now: @escaping () -> Date = Date.init,
    clock: @escaping () -> ContinuousClock.Instant = { .now },
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) {
    self.source = source
    self.owner = owner
    self.now = now
    self.clock = clock
    self.sleep = sleep
  }

  /// Whether this account session has a way to read its limits.
  public var isAvailable: Bool { owner != nil && source != nil && !isInvalidated }

  /// The panel opened: reads unless a recent result or a read under way already answers.
  public func open() {
    guard isAvailable, !state.isReading else { return }
    if case .read = state, let lastSuccess, clock() - lastSuccess < Self.reuseInterval { return }
    start()
  }

  /// The person asked for a fresh read. A read under way already is the fresh read.
  public func refresh() {
    guard isAvailable, !state.isReading else { return }
    start()
  }

  public func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    generation &+= 1
    task?.cancel()
    task = nil
    state = .neverRead
  }

  private func start() {
    guard let source, let owner else { return }
    generation &+= 1
    let token = generation
    state = .reading(previous: state.record)
    var wait: Duration?
    if let lastStart {
      let remaining = Self.minimumInterval - (clock() - lastStart)
      if remaining > .zero { wait = remaining }
    }
    task?.cancel()
    task = Task { [weak self, sleep] in
      do {
        if let wait { try await sleep(wait) }
        guard let self, self.accepts(token) else { return }
        self.lastStart = self.clock()
        let inputs = try await source.read(owner: owner)
        self.finish(token, .success(inputs))
      } catch {
        self?.finish(token, .failure(error))
      }
    }
  }

  private func accepts(_ token: UInt64) -> Bool { !isInvalidated && token == generation }

  private func finish(_ token: UInt64, _ result: Result<ComposeCapabilityInputs, any Error>) {
    guard accepts(token), case .reading(let previous) = state else { return }
    switch result {
    case .success(let inputs):
      guard inputs.owner == owner else {
        state = .failed(.unavailable, previous: previous)
        return
      }
      lastSuccess = clock()
      state = .read(
        ComposeCapabilitiesRecord(
          capabilities: .evaluate(claims: inputs.claims, config: inputs.config), readAt: now()))
    case .failure(let error):
      if error is CancellationError || Task.isCancelled {
        state = previous.map { .read($0) } ?? .neverRead
      } else {
        state = .failed(Self.failure(of: error), previous: previous)
      }
    }
  }

  static func failure(of error: any Error) -> ComposeCapabilitiesFailure {
    switch error as? ComposeCapabilitiesError {
    case .unavailable?: .unavailable
    case .claimsUnrecognized?: .claimsUnrecognized
    case .configurationUnrecognized?: .configurationUnrecognized
    case nil: .request(ApplicationErrors.timelineFailure(of: error))
    }
  }
}
