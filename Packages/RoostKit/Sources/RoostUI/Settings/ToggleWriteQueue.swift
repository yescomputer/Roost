import RoostDomain
import Synchronization

nonisolated enum SingleToggle: Hashable, Sendable {
  case value
}

typealias ToggleWriteQueue<Field: Hashable & Sendable, Value: Equatable & Sendable> =
  SerializedWriteQueue<Field, PostActionResult<Value>>

/// Serialize writes to one endpoint. A queued write can be withdrawn independently.
/// A dispatched request keeps its turn through journal settlement, even on cancellation.
@MainActor final class SerializedWriteQueue<Field: Hashable & Sendable, Outcome: Sendable> {
  private nonisolated final class Intent: Sendable {
    let field: Field
    let enabled: Bool
    private let cancelled = Mutex(false)

    init(_ field: Field, _ enabled: Bool) {
      self.field = field
      self.enabled = enabled
    }

    var isCancelled: Bool { cancelled.withLock { $0 } }
    func cancel() { cancelled.withLock { $0 = true } }
  }

  private var active: Intent?
  private var request: Task<Outcome?, Never>?
  private var queued: [(intent: Intent, turn: CheckedContinuation<Bool, Never>)] = []
  private var stopped = false

  private var pending: [Field: Bool] {
    var values: [Field: Bool] = [:]
    if let active { values[active.field] = active.enabled }
    for item in queued where !item.intent.isCancelled {
      values[item.intent.field] = item.intent.enabled
    }
    return values
  }

  func stop() {
    stopped = true
    request?.cancel()
    request = nil
    active = nil
    discardWaiting()
  }

  func discardWaiting() {
    let waiting = queued
    queued = []
    for item in waiting { item.turn.resume(returning: false) }
  }

  func submit(
    _ enabled: Bool,
    for field: Field,
    publish: ([Field: Bool]) -> Void,
    canSend: @escaping @MainActor () -> Bool = { true },
    send: @escaping @MainActor () async -> Outcome,
    receive: (Outcome) -> Void
  ) async {
    guard !stopped, !Task.isCancelled else { return }
    let intent = Intent(field, enabled)
    if active == nil {
      active = intent
      publish(pending)
    } else {
      let acquired = await withTaskCancellationHandler {
        await withCheckedContinuation { turn in
          queued.append((intent, turn))
          publish(pending)
        }
      } onCancel: {
        // The predecessor may finish before the MainActor processes the withdrawal.
        intent.cancel()
        Task { @MainActor [weak self] in self?.withdraw(intent) }
      }
      guard acquired else {
        if !stopped { publish(pending) }
        return
      }
    }
    guard !stopped, active === intent else { return }
    defer {
      if active === intent {
        request = nil
        active = nil
        while !queued.isEmpty {
          let next = queued.removeFirst()
          if next.intent.isCancelled {
            next.turn.resume(returning: false)
          } else {
            active = next.intent
            next.turn.resume(returning: true)
            break
          }
        }
        publish(pending)
      }
    }
    guard !Task.isCancelled else { return }
    let work = Task { @MainActor () -> Outcome? in
      guard !Task.isCancelled,
        !queued.contains(where: { $0.intent.field == field && !$0.intent.isCancelled }),
        canSend()
      else { return nil }
      return await send()
    }
    request = work
    let result = await withTaskCancellationHandler {
      await work.value
    } onCancel: {
      work.cancel()
    }
    if !stopped, let result { receive(result) }
  }

  private func withdraw(_ intent: Intent) {
    if let index = queued.firstIndex(where: { $0.intent === intent }) {
      queued.remove(at: index).turn.resume(returning: false)
    }
  }
}

extension PostActionResult {
  /// A dispatched write with no definitive outcome must be reconciled before another write.
  var requiresSettingsRefresh: Bool {
    switch outcome {
    case .unknown: true
    case .notSent: dispatched
    case .confirmed, .refused: false
    }
  }

  /// A cancelled caller can safely drop a write only if the service never sent it.
  func acceptingSettingsChange() -> Self? {
    guard Task.isCancelled else { return self }
    guard dispatched || outcome == .unknown else { return nil }
    return Self(attempt: attempt, outcome: .unknown, dispatched: dispatched)
  }
}
