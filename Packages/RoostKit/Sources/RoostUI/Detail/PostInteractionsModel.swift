import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

/// Likes, reposts and bookmarks as the pages show them. A press shows its new state and count at
/// once and is sent through the account's interaction queue; nothing is saved before X confirms
/// it. A change X refused, or whose answer was lost, is reported once and the post shows its
/// confirmed state again; the writes are idempotent, so Retry simply sends it again.
@MainActor @Observable
public final class PostInteractionsModel {
  public typealias StateReading = @MainActor (PostInteractionTarget) async throws -> Bool
  private let coordinator: PostInteractionCoordinator?
  @ObservationIgnored private let read: StateReading?
  /// Observed as a whole; views read one target through `state(_:)`, so a press redraws only
  /// its post.
  @ObservationIgnored private var storedStates: [PostInteractionTarget: IntentState<Bool>] = [:]
  private(set) var states: [PostInteractionTarget: IntentState<Bool>] {
    get {
      access(keyPath: \.states)
      return storedStates
    }
    set {
      let old = storedStates
      withMutation(keyPath: \.states) { storedStates = newValue }
      stateSlots.publish(from: old, to: newValue)
    }
  }
  /// Unknown results whose read-only check is running; views read `isChecking(_:)`.
  @ObservationIgnored private var storedChecking: Set<PostInteractionTarget> = []
  private(set) var checking: Set<PostInteractionTarget> {
    get {
      access(keyPath: \.checking)
      return storedChecking
    }
    set {
      let old = storedChecking
      withMutation(keyPath: \.checking) { storedChecking = newValue }
      checkingSlots.publish(from: old, to: newValue)
    }
  }
  @ObservationIgnored private let stateSlots =
    KeyedObservation<PostInteractionTarget, IntentState<Bool>>()
  @ObservationIgnored private let checkingSlots = KeyedObservation<PostInteractionTarget, Bool>()
  /// `states[target]`, observed for that target only.
  func state(_ target: PostInteractionTarget) -> IntentState<Bool>? {
    stateSlots.value(for: target, current: storedStates[target])
  }
  /// `checking.contains(target)`, observed for that target only.
  func isChecking(_ target: PostInteractionTarget) -> Bool {
    checkingSlots.contains(target, current: storedChecking.contains(target))
  }
  /// The newest change that failed or whose result is unknown, until the page has said so.
  public var failure: PostInteractionTarget?
  /// Counts failed changes, so a page can play one error haptic for each.
  public private(set) var failureFeedback = 0
  public var cacheWriteFailed = false
  public private(set) var cacheWriteFailures: Set<AccountRef> = []
  @ObservationIgnored private var observing: Task<Void, Never>?
  @ObservationIgnored private var saving: Task<Void, Never>?
  @ObservationIgnored private var registration: Task<Void, Never>?
  /// The account sessions the journal admits; nil before the first synchronization.
  @ObservationIgnored private var owners: Set<AccountRef>?

  /// Without a coordinator (no account can write) the buttons show confirmed state only.
  /// `read` fetches X's current state for the read-only check of an unknown result.
  public init(coordinator: PostInteractionCoordinator?, read: StateReading? = nil) {
    self.coordinator = coordinator
    self.read = read
    guard let coordinator else { return }
    let (registrations, registered) = AsyncStream<Void>.makeStream()
    observing = Task { [weak self] in
      let changes = await coordinator.changes()
      registered.yield(())
      for await (target, state) in changes {
        guard let self else { return }
        self.update(target, state)
      }
    }
    saving = Task { [weak self] in
      let events = await coordinator.events()
      registered.yield(())
      for await event in events {
        if event.cacheSaved == false {
          self?.cacheWriteFailed = true
          self?.cacheWriteFailures.insert(event.target.owner)
        }
      }
    }
    registration = Task {
      var count = 0
      for await _ in registrations {
        count += 1
        if count == 2 { break }
      }
      registered.finish()
    }
  }

  deinit {
    observing?.cancel()
    saving?.cancel()
    registration?.cancel()
  }

  /// Both streams must be subscribed before an externally initiated write can finish.
  func prepareObservation() async { await registration?.value }

  /// Admits the current account sessions and forgets every other session's changes.
  package func synchronize(_ owners: Set<AccountRef>) async {
    self.owners = owners
    states = states.filter { owners.contains($0.key.owner) }
    checking = checking.filter { owners.contains($0.owner) }
    if let failure, !owners.contains(failure.owner) { self.failure = nil }
    guard let coordinator else { return }
    await registration?.value
    await coordinator.synchronize(owners)
  }

  private func admits(_ owner: AccountRef) -> Bool { owners?.contains(owner) ?? true }

  private func update(_ target: PostInteractionTarget, _ state: IntentState<Bool>) {
    guard admits(target.owner) else { return }
    let previous = states[target]
    if case .idle = state {
      states.removeValue(forKey: target)
    } else {
      states[target] = state
    }
    switch state {
    case .failed:
      failure = target
      failureFeedback &+= 1
    case .unknown:
      // Not a failure: no error tap, and never a success one. A result restored after a
      // restart shows in place only; the notice is for a change sent from this page.
      if case .pending = previous { failure = target }
    default: break
    }
  }

  public func dismissCacheFailure(for owner: AccountRef) {
    cacheWriteFailures.remove(owner)
    cacheWriteFailed = !cacheWriteFailures.isEmpty
  }
  /// Rechecks before repeating; a newer intent, account or dismissed notice cancels the retry.
  /// A definite failure left X unchanged, so the same idempotent write is sent again at once;
  /// only an unknown result reads first (`checkResult`).
  public func retryFailure(isCurrent: @MainActor () -> Bool) async -> Bool {
    guard let coordinator, let target = failure, case .failed(let desired) = states[target],
      isCurrent()
    else { return false }
    states[target] = .pending(desired)
    if failure == target { failure = nil }
    await coordinator.submit(desired, target: target, confirmed: !desired)
    return true
  }

  /// Reads X's state for a change whose result is unknown and settles it from that read alone.
  /// Nothing is sent again; a read showing the change records it like a confirmation. The check
  /// is bound to the unknown operation and the account session it started under: if either
  /// changes before the read returns, it settles nothing.
  @discardableResult
  public func checkResult(
    _ target: PostInteractionTarget, read override: StateReading? = nil,
    isCurrent: @MainActor () -> Bool = { true }
  ) async -> Bool {
    guard let coordinator, let read = override ?? read, case .unknown(let sent) = states[target],
      !checking.contains(target), isCurrent(), admits(target.owner)
    else { return false }
    checking.insert(target)
    defer { checking.remove(target) }
    guard let operation = await coordinator.operationForCheck(target) else { return false }
    do {
      let value = try await read(target)
      guard isCurrent(), admits(target.owner), states[target] == .unknown(sent),
        await coordinator.settleUnknown(value, target: target, operation: operation)
      else { return false }
      if await coordinator.state(for: target) == .idle { states.removeValue(forKey: target) }
      if failure == target { failure = nil }
      return true
    } catch { return false }
  }

  /// The button's own read-only check, when the result of its last change is unknown.
  func checkResult(_ action: PostAction, of post: PostRowModel) {
    guard let target = Self.target(action, of: post) else { return }
    Task { await checkResult(target) }
  }

  public var available: Bool { coordinator != nil }
  /// Whether a read-only check is available for unknown results.
  var canCheckResults: Bool { read != nil }

  static func target(_ action: PostAction, of post: PostRowModel) -> PostInteractionTarget? {
    post.id.map { PostInteractionTarget(owner: post.owner, post: $0, action: action) }
  }

  /// The value X last confirmed for the post, whatever is waiting or unknown.
  func confirmedValue(_ action: PostAction, of post: PostRowModel) -> Bool {
    post.viewer[action.field] ?? false
  }

  func isUnknown(_ action: PostAction, of post: PostRowModel) -> Bool {
    guard let target = Self.target(action, of: post), case .unknown = state(target) else {
      return false
    }
    return true
  }

  func isChecking(_ action: PostAction, of post: PostRowModel) -> Bool {
    Self.target(action, of: post).map(isChecking) ?? false
  }

  /// The value asked for while a change waits, else the confirmed value; a press asks for its
  /// opposite and the repost menu names it.
  func isOn(_ action: PostAction, of post: PostRowModel) -> Bool {
    if let target = Self.target(action, of: post), case .pending(let value) = state(target) {
      return value
    }
    return post.viewer[action.field] ?? false
  }

  func isPending(_ action: PostAction, of post: PostRowModel) -> Bool {
    guard let target = Self.target(action, of: post), case .pending = state(target) else {
      return false
    }
    return true
  }

  /// The count X last confirmed, moved by one while a change that turns the action on or off
  /// waits, so the press shows at once; a refusal puts the confirmed count back.
  func count(_ action: PostAction, of post: PostRowModel) -> Int? {
    guard let confirmed = post.counts[action.count] else { return nil }
    // An unknown starting state shows the change but does not guess the count.
    guard let target = Self.target(action, of: post), case .pending(let value) = state(target),
      let was = post.viewer[action.field], value != was
    else { return confirmed }
    return max(0, confirmed + (value ? 1 : -1))
  }

  /// Asks for the opposite of what the button shows.
  func requestToggle(
    _ action: PostAction, of post: PostRowModel,
    confirmation: ActionConfirmation?, required: Bool
  ) {
    guard !isPending(action, of: post) else { return }
    guard !isUnknown(action, of: post) else {
      checkResult(action, of: post)
      return
    }
    let previous = isOn(action, of: post)
    let perform: @MainActor () -> Void = { [weak self] in
      guard let self, !self.isPending(action, of: post), self.isOn(action, of: post) == previous
      else { return }
      self.toggle(action, of: post)
    }
    guard action == .like, required else {
      perform()
      return
    }
    confirmation?.request(
      owner: post.owner,
      title: previous ? String(localized: "Unlike") : String(localized: "Like"),
      message: [
        (post.author?.username.map { "@" + $0 } ?? post.author?.name).map {
          String(localized: "Post author: \($0)")
        },
        post.text.map { String($0.characters.prefix(180)) },
      ].compactMap { $0 }.joined(separator: "\n"), required: true,
      heading: previous
        ? String(localized: "Remove this like?") : String(localized: "Like this post?"),
      cancelTitle: previous ? String(localized: "Keep like") : String(localized: "Not now"),
      perform: perform)
  }

  func toggle(_ action: PostAction, of post: PostRowModel) {
    guard let coordinator, let target = Self.target(action, of: post),
      !isUnknown(action, of: post)
    else { return }
    let desired = !isOn(action, of: post)
    let confirmed = post.viewer[action.field] ?? false
    states[target] = .pending(desired)
    Task { [registration] in
      await registration?.value
      await coordinator.submit(desired, target: target, confirmed: confirmed)
    }
  }
}
