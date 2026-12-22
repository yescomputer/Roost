import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

@MainActor @Observable public final class TrendFeedbackModel {
  public let owner: AccountRef?
  public private(set) var isInvalidated = false
  public private(set) var states: [ExploreTrend.Identity: TrendFeedbackState] = [:] {
    didSet { history = Self.history(states) }
  }
  /// Hidden or unsettled trends in a stable order, kept with `states` instead of per redraw.
  public private(set) var history: [TrendFeedbackState] = []
  public private(set) var busy: Set<ExploreTrend.Identity> = []
  public private(set) var reading: Set<ExploreTrend.Identity> = []
  public private(set) var failed: Set<ExploreTrend.Identity> = []
  @ObservationIgnored private let source: (any TrendFeedbackServing)?
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private var requests: [ExploreTrend.Identity: UUID] = [:]
  public init(source: (any TrendFeedbackServing)?, owner: AccountRef? = nil) {
    self.source = source
    self.owner = owner
  }
  public var available: Bool { source?.available == true }
  /// Whether a trend's feedback has a line of its own under the trend: a result to report, an
  /// undo to offer, or a request on its way.
  func showsStatus(_ identity: ExploreTrend.Identity) -> Bool {
    if busy.contains(identity) || reading.contains(identity) || failed.contains(identity) {
      return true
    }
    guard let state = states[identity] else { return false }
    if state.hidden || (state.restored == false && state.retired) { return true }
    switch state.result?.outcome {
    case nil, .confirmed: return false
    case .notSent, .refused, .unknown: return true
    }
  }
  public func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    generation = UUID()
    states = [:]
    busy = []
    reading = []
    failed = []
    requests = [:]
  }
  public func retain(_ owners: Set<AccountRef>) async { await source?.retain(owners) }
  private static func history(_ states: [ExploreTrend.Identity: TrendFeedbackState])
    -> [TrendFeedbackState]
  {
    states.values.filter { $0.hidden || $0.result?.outcome == .unknown }
      .sorted { $0.id.uuidString < $1.id.uuidString }
  }
  public func prepare(_ position: FeedbackPosition, identity: ExploreTrend.Identity) async {
    guard !isInvalidated, let owner, owner == position.binding.account, let source,
      !busy.contains(identity)
    else {
      return
    }
    let ticket = UUID()
    let scope = generation
    requests[identity] = ticket
    reading.insert(identity)
    failed.remove(identity)
    defer { if generation == scope, requests[identity] == ticket { reading.remove(identity) } }
    let state = await source.prepare(position)
    guard !isInvalidated, generation == scope, self.owner == owner, requests[identity] == ticket,
      !Task.isCancelled
    else { return }
    guard let state, state.owner == owner, state.identity == identity else {
      failed.insert(identity)
      return
    }
    states[identity] = state
  }
  /// A menu choice belongs to the appearance and account that presented it.
  func submit(
    _ identity: ExploreTrend.Identity, choice: TrendFeedbackMenu.Choice,
    at position: FeedbackPosition
  ) async {
    guard !isInvalidated, owner == position.binding.account else { return }
    let scope = generation
    await prepare(position, identity: identity)
    guard !isInvalidated, generation == scope, owner == position.binding.account,
      !failed.contains(identity)
    else {
      return
    }
    guard states[identity]?.menu.choices.contains(choice) == true else {
      failed.insert(identity)
      return
    }
    await submit(identity, key: choice.id)
  }
  public func submit(_ identity: ExploreTrend.Identity, key: String) async {
    guard let state = states[identity], !state.hidden, !state.retired,
      state.result?.outcome != .unknown, state.menu.choices.contains(where: { $0.id == key })
    else { return }
    // The trend hides while its signal is in flight and returns if X refuses it.
    await perform(identity, hiding: true) { source, owner in
      await source.submit(state.id, key: key, owner: owner)
    }
  }
  public func undo(_ identity: ExploreTrend.Identity) async {
    guard let state = states[identity], state.hidden, !state.retired,
      state.result?.outcome == .confirmed(.ack)
    else { return }
    await perform(identity) { source, owner in await source.undo(state.id, owner: owner) }
  }
  public func retry(_ identity: ExploreTrend.Identity) async {
    guard let state = states[identity], state.result?.outcome == .unknown else { return }
    await perform(identity) { source, owner in await source.retry(state.id, owner: owner) }
  }
  private func perform(
    _ identity: ExploreTrend.Identity, hiding: Bool = false,
    action: (any TrendFeedbackServing, AccountRef) async -> TrendFeedbackState?
  ) async {
    guard !isInvalidated, let source, let owner, !busy.contains(identity),
      !reading.contains(identity)
    else {
      return
    }
    let scope = generation
    let ticket = UUID()
    requests[identity] = ticket
    busy.insert(identity)
    failed.remove(identity)
    defer { if generation == scope, requests[identity] == ticket { busy.remove(identity) } }
    let previous = states[identity]
    if hiding { states[identity]?.hidden = true }
    let result = await action(source, owner)
    guard !isInvalidated, generation == scope, self.owner == owner, requests[identity] == ticket
    else { return }
    guard let result, result.owner == owner, result.identity == identity else {
      states[identity] = previous
      failed.insert(identity)
      return
    }
    states[identity] = result
  }
}
