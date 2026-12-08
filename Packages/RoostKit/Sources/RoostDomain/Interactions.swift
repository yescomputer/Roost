public import Foundation
public import RoostIdentity

public enum IntentState<Value: Equatable & Sendable>: Sendable, Equatable {
  case idle
  case pending(Value)
  /// The newest intent could not be confirmed; the last confirmed value still stands.
  case failed(Value)
  /// The intent was sent, but nothing confirmed or refused it. It is never sent again by
  /// itself, and no newer intent is taken until a read settles it.
  case unknown(Value)
}

/// Thrown by a writer whose request reached the transport without an answer that confirmed or
/// refused it: a timeout, a lost connection, a cancellation or an answer it could not read.
public struct MutationOutcomeUnknown: Error, Sendable, Equatable {
  public init() {}
}

/// A write whose answer was lost but which is idempotent: repeating it, or sending the newest
/// intent, is safe because X reports an already-satisfied state as success. The object is not
/// locked waiting for a read; the same intent fails visibly for a retry, and a newer one is sent.
public struct MutationOutcomeRetryable: Error, Sendable, Equatable {
  public init() {}
}

/// Thrown by a sender that found an earlier send of the same object still unanswered: nothing is
/// sent, and the object waits for a read of that earlier operation instead.
public struct UnansweredIntent<Value: Sendable>: Error, Sendable {
  public let value: Value
  public let operation: UUID
  public init(value: Value, operation: UUID) {
    self.value = value
    self.operation = operation
  }
}

/// Keeps one request per object in flight and always converges on the newest intent. A result
/// confirms only the value that was sent; it never overwrites a newer desired value.
public actor IntentQueue<Key: Hashable & Sendable, Value: Equatable & Sendable, Receipt: Sendable> {
  /// Sends one intent under its operation ID; returning means the server now holds the sent value.
  public typealias Send = @Sendable (Key, Value, UUID) async throws -> Receipt
  /// Records a confirmation. The operation ID is unique to one send.
  public typealias Confirm = @Sendable (Key, Value, Receipt, UUID) async -> Void

  private enum Halt { case failed, unknown }
  private struct Worker {
    var desired: Value
    var confirmed: Value
    var running = false
    var halt: Halt?
    /// The send whose answer is unknown; only a read of that operation settles it.
    var operation: UUID?
  }
  private let send: Send
  private let confirm: Confirm
  private var workers: [Key: Worker] = [:]
  /// Operations already answered or settled; a marker of one read back late restores nothing.
  private var settled: Set<UUID> = []
  private var observers: [UUID: AsyncStream<(Key, IntentState<Value>)>.Continuation] = [:]

  public init(send: @escaping Send, confirm: @escaping Confirm) {
    self.send = send
    self.confirm = confirm
  }

  /// Records the newest desired value against the value the caller last saw confirmed. An
  /// intent whose result is unknown takes no newer one until `resolve` settles it.
  public func submit(_ desired: Value, for key: Key, confirmed baseline: Value) {
    var worker = workers[key] ?? Worker(desired: desired, confirmed: baseline)
    guard worker.halt != .unknown else {
      publish(key)
      return
    }
    if worker.halt == .failed, !worker.running { worker.confirmed = baseline }
    worker.desired = desired
    worker.halt = nil
    workers[key] = worker
    publish(key)
    advance(key)
  }

  /// A read settled the unknown result of `operation`: the object returns to idle without
  /// sending anything. A read of an older operation settles nothing.
  @discardableResult public func resolve(_ key: Key, operation: UUID) -> Bool {
    guard let worker = workers[key], !worker.running, worker.halt == .unknown,
      worker.operation == operation
    else { return false }
    settled.insert(operation)
    workers.removeValue(forKey: key)
    publish(key)
    return true
  }

  /// The operation whose unknown result the object waits on.
  public func unknownOperation(for key: Key) -> UUID? {
    guard let worker = workers[key], worker.halt == .unknown else { return nil }
    return worker.operation
  }

  /// Restores an unknown result saved before a restart or by another process. A send already
  /// under way is left alone: its own sender finds the saved operation before sending.
  public func restoreUnknown(_ value: Value, operation: UUID, for key: Key) {
    guard !settled.contains(operation) else { return }
    if let worker = workers[key] {
      guard !worker.running, worker.halt != nil, worker.operation != operation else { return }
    }
    workers[key] = Worker(desired: value, confirmed: value, halt: .unknown, operation: operation)
    publish(key)
  }

  /// Forgets every object outside `keep`, such as those of a removed account.
  public func retain(where keep: (Key) -> Bool) {
    for key in workers.keys where !keep(key) {
      workers.removeValue(forKey: key)
      publish(key)
    }
  }

  public func state(for key: Key) -> IntentState<Value> {
    guard let worker = workers[key] else { return .idle }
    switch worker.halt {
    case .failed: return .failed(worker.desired)
    case .unknown: return .unknown(worker.desired)
    case nil: return .pending(worker.desired)
    }
  }

  public func changes() -> AsyncStream<(Key, IntentState<Value>)> {
    let id = UUID()
    let pair = AsyncStream<(Key, IntentState<Value>)>.makeStream()
    observers[id] = pair.continuation
    pair.continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
    return pair.stream
  }

  private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
  private func publish(_ key: Key) {
    let value = state(for: key)
    for observer in observers.values { observer.yield((key, value)) }
  }

  private func advance(_ key: Key) {
    guard var worker = workers[key], !worker.running, worker.halt == nil else { return }
    guard worker.desired != worker.confirmed else {
      workers.removeValue(forKey: key)
      publish(key)
      return
    }
    let value = worker.desired
    let operation = UUID()
    worker.running = true
    worker.operation = operation
    workers[key] = worker
    Task { [weak self, send] in
      let result: Result<Receipt, any Error>
      do { result = .success(try await send(key, value, operation)) } catch {
        result = .failure(error)
      }
      await self?.finish(key, sent: value, operation: operation, result: result)
    }
  }

  private func finish(_ key: Key, sent: Value, operation: UUID, result: Result<Receipt, any Error>)
    async
  {
    // The worker stays running until the confirmation is recorded, so the next send (and its
    // commit) cannot overtake this one.
    if case .success(let receipt) = result { await confirm(key, sent, receipt, operation) }
    guard var worker = workers[key], worker.operation == operation else { return }
    worker.running = false
    switch result {
    case .success: worker.confirmed = sent
    case .failure(let error) where error is MutationOutcomeUnknown:
      // X may hold the sent value. A newer intent would be sent against a state nobody knows,
      // so it is dropped and the sent value waits for a read.
      worker.desired = sent
      worker.halt = .unknown
      worker.operation = operation
    case .failure(let error) where error is MutationOutcomeRetryable:
      // X may hold the sent value. Repeating it is safe, so the same intent fails for a retry
      // and a newer one is sent against the sent value.
      if worker.desired == sent { worker.halt = .failed } else { worker.confirmed = sent }
    case .failure(let error as UnansweredIntent<Value>):
      // An earlier send is still unanswered; nothing was sent and the read waits on that one.
      worker.desired = error.value
      worker.halt = .unknown
      worker.operation = error.operation
    case .failure:
      // Only the intent that was sent failed; a newer intent still gets its own attempt.
      if worker.desired == sent { worker.halt = .failed }
    }
    if worker.halt != .unknown || worker.operation != operation { settled.insert(operation) }
    workers[key] = worker
    publish(key)
    advance(key)
  }
}

public enum PostAction: String, Sendable, Codable, CaseIterable {
  case like, repost, bookmark
  public var field: PostViewerField {
    switch self {
    case .like: .liked
    case .repost: .reposted
    case .bookmark: .bookmarked
    }
  }
  public var count: PostCount {
    switch self {
    case .like: .likes
    case .repost: .reposts
    case .bookmark: .bookmarks
    }
  }
}

/// Whether the server applied the change or reported that its state already matched.
public enum MutationOutcome: Sendable, Equatable { case applied, alreadySatisfied }

/// Business codes meaning "already in that state", scoped to one action and direction. The same
/// code for any other action or direction stays an error.
public struct AlreadySatisfiedCodes: Sendable {
  public struct Scope: Hashable, Sendable {
    public let action: PostAction
    public let desired: Bool
    public init(_ action: PostAction, desired: Bool) {
      self.action = action
      self.desired = desired
    }
  }
  private let codes: [Scope: Set<Int>]
  public init(_ codes: [Scope: Set<Int>] = [:]) { self.codes = codes }
  public func satisfied(_ action: PostAction, desired: Bool, serviceCodes: [Int]) -> Bool {
    !(codes[Scope(action, desired: desired)] ?? []).isDisjoint(with: serviceCodes)
  }
}

/// Deletes one of the account's own posts; returning means X confirmed it.
public protocol PostDeleting: Sendable {
  func delete(_ post: PostIdentity, owner: AccountRef) async throws
}

public protocol PostMutationPerforming: Sendable {
  /// Sends one reviewed write and reports how the server confirmed it; throws otherwise.
  func perform(_ action: PostAction, desired: Bool, post: PostIdentity, owner: AccountRef)
    async throws -> MutationOutcome
}

public struct PostInteractionTarget: Hashable, Sendable {
  public let owner: AccountRef
  public let post: PostIdentity
  public let action: PostAction
  public init(owner: AccountRef, post: PostIdentity, action: PostAction) {
    self.owner = owner
    self.post = post
    self.action = action
  }
}

public struct PostInteractionEvent: Sendable, Equatable {
  public let target: PostInteractionTarget
  public let value: Bool
  public let operation: UUID
  public var cacheSaved: Bool? = nil
}

/// Commits each confirmation once, moves counts only for applied changes from a known previous
/// state, and broadcasts the confirmed state.
private actor InteractionLedger {
  private let store: TimelineStore
  private let persistence: (any RepostRemovalSaving)?
  private let interactionPersistence: (any PostInteractionSaving)?
  private var committed: Set<UUID> = []
  private var persisting: Task<Void, Never>?
  private var subscribers: [UUID: AsyncStream<PostInteractionEvent>.Continuation] = [:]
  init(
    store: TimelineStore, persistence: (any RepostRemovalSaving)?,
    interactionPersistence: (any PostInteractionSaving)?
  ) {
    self.store = store
    self.persistence = persistence
    self.interactionPersistence = interactionPersistence
  }

  /// The shared post changes at once; the offline copy is written afterwards, in order, outside
  /// the object's queue, so the next press never waits for the disk.
  func commit(
    _ target: PostInteractionTarget, value: Bool, outcome: MutationOutcome, operation: UUID
  ) async {
    guard committed.insert(operation).inserted else { return }
    let confirmation: ConfirmedPostInteraction?
    let removal: ConfirmedRepostRemoval?
    do {
      (confirmation, removal) = try await store.confirmPostInteraction(
        target.action, value: value, outcome: outcome,
        post: target.post, account: target.owner)
    } catch { return }
    let previous = persisting
    persisting = Task { [weak self] in
      await previous?.value
      await self?.persist(
        target, value: value, operation: operation, confirmation: confirmation, removal: removal)
    }
  }

  private func persist(
    _ target: PostInteractionTarget, value: Bool, operation: UUID,
    confirmation: ConfirmedPostInteraction?, removal: ConfirmedRepostRemoval?
  ) async {
    var cacheSaved: Bool?
    if let removal, let persistence {
      do {
        let retired = try await persistence.saveRepostRemoval(removal, owner: target.owner)
        try await store.retireReposts(retired, account: target.owner)
        cacheSaved = true
      } catch is OwnershipError { return } catch {
        cacheSaved = false
      }
    }
    if let confirmation, let interactionPersistence {
      do {
        try await interactionPersistence.savePostInteraction(confirmation, owner: target.owner)
        if cacheSaved != false { cacheSaved = true }
      } catch is OwnershipError { return } catch {
        cacheSaved = false
      }
    }
    let event = PostInteractionEvent(
      target: target, value: value, operation: operation, cacheSaved: cacheSaved)
    for subscriber in subscribers.values { subscriber.yield(event) }
  }

  func events() -> AsyncStream<PostInteractionEvent> {
    let id = UUID()
    let pair = AsyncStream<PostInteractionEvent>.makeStream()
    subscribers[id] = pair.continuation
    pair.continuation.onTermination = { [weak self] _ in Task { await self?.removeSubscriber(id) } }
    return pair.stream
  }
  private func removeSubscriber(_ id: UUID) { subscribers.removeValue(forKey: id) }
}

/// Server-first likes, reposts and bookmarks. Nothing is committed before the server confirms;
/// each confirmation updates the account's shared post once, so every page shows it.
///
/// The writes are idempotent (X reports an already-satisfied state as success), so nothing is
/// saved to disk before a tap is sent and a lost answer never locks the button: the same intent
/// fails for a retry and a newer one is sent. The offline copy is written after the answer,
/// outside the object's queue, so the next tap never waits for the disk.
public actor PostInteractionCoordinator {
  private let queue: IntentQueue<PostInteractionTarget, Bool, MutationOutcome>
  private let ledger: InteractionLedger

  public init(
    store: TimelineStore, performer: any PostMutationPerforming,
    persistence: (any RepostRemovalSaving)? = nil,
    interactionPersistence: (any PostInteractionSaving)? = nil
  ) {
    let ledger = InteractionLedger(
      store: store, persistence: persistence,
      interactionPersistence: interactionPersistence ?? (persistence as? any PostInteractionSaving))
    self.ledger = ledger
    queue = IntentQueue(
      send: { target, desired, _ in
        do {
          return try await performer.perform(
            target.action, desired: desired, post: target.post, owner: target.owner)
        } catch is MutationOutcomeUnknown {
          throw MutationOutcomeRetryable()
        }
      },
      confirm: { target, value, outcome, operation in
        await ledger.commit(target, value: value, outcome: outcome, operation: operation)
      })
  }

  /// Forgets every object outside `owners`' sessions, such as a removed account's.
  public func synchronize(_ owners: Set<AccountRef>) async {
    await queue.retain { owners.contains($0.owner) }
  }

  /// The operation an unknown result waits on, captured before its read-only check.
  public func unknownOperation(for target: PostInteractionTarget) async -> UUID? {
    await queue.unknownOperation(for: target)
  }

  /// Capture the operation before starting its read.
  public func operationForCheck(_ target: PostInteractionTarget) async -> UUID? {
    await queue.unknownOperation(for: target)
  }

  /// A read-only check of `operation` answered: X holds `value`. A read showing the sent value
  /// records it like a confirmation; either way nothing is sent again. A check of an operation
  /// that is no longer the one waiting, or whose owner is no longer admitted, settles nothing.
  @discardableResult
  public func settleUnknown(_ value: Bool, target: PostInteractionTarget, operation: UUID) async
    -> Bool
  {
    guard await queue.unknownOperation(for: target) == operation,
      case .unknown(let sent) = await queue.state(for: target)
    else { return false }
    if value == sent {
      await ledger.commit(target, value: value, outcome: .alreadySatisfied, operation: operation)
    }
    return await queue.resolve(target, operation: operation)
  }

  /// Records the newest intent; `confirmed` is the state the caller's page last showed.
  public func submit(_ desired: Bool, target: PostInteractionTarget, confirmed: Bool) async {
    await queue.submit(desired, for: target, confirmed: confirmed)
  }

  /// An independent read confirmed the requested state. Preserve the same durable markers
  /// as a satisfied write, without sending a duplicate mutation or moving counts again.
  public func reconcileRead(_ value: Bool, target: PostInteractionTarget) async {
    switch await queue.state(for: target) {
    case .failed(value):
      await ledger.commit(target, value: value, outcome: .alreadySatisfied, operation: UUID())
      await queue.submit(value, for: target, confirmed: value)
    case .unknown:
      // Only `settleUnknown`, bound to the operation its check read, settles an unknown result.
      return
    default: return
    }
  }

  public func state(for target: PostInteractionTarget) async -> IntentState<Bool> {
    await queue.state(for: target)
  }

  public func events() async -> AsyncStream<PostInteractionEvent> { await ledger.events() }

  /// Each target's intent as it changes: pending, failed, unknown, or idle once settled.
  public func changes() async -> AsyncStream<(PostInteractionTarget, IntentState<Bool>)> {
    await queue.changes()
  }
}
