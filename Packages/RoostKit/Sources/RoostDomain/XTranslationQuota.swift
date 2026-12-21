package import Foundation
package import RoostIdentity

/// Only the server's counters and deadlines survive a session. Never store a post or a header.
package struct XTranslationBudget: Codable, Equatable, Sendable {
  package var limit: Int?
  package var remaining: Int?
  package var reset: Date?
  package var blockedUntil: Date?
  private var failures = 0

  package init() {}

  package var ahead: Int {
    guard let remaining else { return 5 }
    guard remaining > 0 else { return 0 }
    guard let limit, limit > 0 else { return 0 }
    switch Double(remaining) / Double(limit) {
    case 0.5...: return 5
    case 0.25...: return 3
    case 0.1...: return 1
    default: return 0
    }
  }

  package func current(at now: Date) -> Self {
    var copy = self
    if let reset, reset <= now {
      copy.remaining = nil
      copy.reset = nil
    }
    if let blockedUntil, blockedUntil <= now { copy.blockedUntil = nil }
    return copy
  }

  package mutating func observe(
    limit: Int?, remaining: Int?, reset: Date?, retry: Date?, limited: Bool, now: Date
  ) {
    if let reset, let previous = self.reset, reset < previous { return }
    self = current(at: now)
    let future = reset.flatMap { $0 > now ? $0 : nil }
    if let future, future != self.reset {
      self.remaining = nil
      self.reset = future
    }
    if let limit, limit > 0 { self.limit = limit }
    if let remaining, remaining >= 0, reset == nil || future != nil {
      self.remaining = min(self.remaining ?? remaining, remaining)
      if self.reset == nil { self.reset = now.addingTimeInterval(60) }
    }
    if limited || remaining == 0 {
      let next =
        [retry, future, self.reset].compactMap { $0 }.filter { $0 > now }.max()
        ?? now.addingTimeInterval(Double(60 << min(failures, 4)))
      blockedUntil = max(blockedUntil ?? next, next)
      if limited { failures = min(4, failures + 1) }
    } else if blockedUntil == nil {
      failures = 0
    }
  }

  func pause(for priority: PostTranslationRequest.Priority) -> Date? {
    if let blockedUntil { return blockedUntil }
    if priority == .manual { return nil }
    if priority == .prefetch && ahead == 0 { return reset }
    if let remaining, let limit, Double(remaining) / Double(limit) < 0.05 { return reset }
    return nil
  }
}

/// A single queue across reading surfaces. Each endpoint has an independent server window.
package actor XTranslationQuota {
  package struct Pause: Sendable, Equatable {
    package let account: AccountID
    package let provider: String
    package let until: Date
  }
  package nonisolated let pauses: AsyncStream<Pause>
  private let events: AsyncStream<Pause>.Continuation

  private struct Key: Hashable, Codable {
    let account: AccountID
    let provider: String

    init(_ request: PostTranslationRequest) {
      account = request.owner.id
      provider = request.providerKey
    }

    init(_ account: AccountID, _ provider: String) {
      self.account = account
      self.provider = provider
    }
  }
  private struct Waiter {
    let id: UUID
    let key: Key
    let priority: PostTranslationRequest.Priority
    let reply: Bool
    let continuation: CheckedContinuation<PostTranslationError?, Never>
  }
  private var waiting: [Waiter] = []
  private var running: [Key: Int] = [:]
  private var replies: Set<Key> = []
  private var speculative: Set<Key> = []
  private var budgets: [Key: XTranslationBudget] = [:]
  private let file: URL?
  private var loaded = false

  package init(file: URL? = nil) {
    self.file = file
    (pauses, events) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
  }

  deinit { events.finish() }

  private func load() {
    guard !loaded else { return }
    loaded = true
    guard let file, let data = try? Data(contentsOf: file),
      let values = try? JSONDecoder().decode([Key: XTranslationBudget].self, from: data)
    else { return }
    budgets = values
  }

  private func save() {
    guard let file, let data = try? JSONEncoder().encode(budgets) else { return }
    try? FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? data.write(to: file, options: .atomic)
  }

  package func removeAccount(_ account: AccountID) {
    load()
    budgets = budgets.filter { $0.key.account != account }
    save()
  }

  package func budget(for account: AccountID, provider: String, now: Date = Date())
    -> XTranslationBudget
  {
    load()
    return budgets[Key(account, provider), default: XTranslationBudget()].current(at: now)
  }

  package func acquire(_ request: PostTranslationRequest) async throws(PostTranslationError) {
    load()
    let id = UUID()
    let denied: PostTranslationError? = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        let waiter = Waiter(
          id: id, key: Key(request), priority: request.priority,
          reply: request.isReply, continuation: continuation)
        waiting.append(waiter)
        drain()
      }
    } onCancel: {
      Task { await self.cancel(id) }
    }
    if let denied { throw denied }
    if Task.isCancelled {
      release(request)
      throw .failed
    }
  }

  private func cancel(_ id: UUID) {
    if let index = waiting.firstIndex(where: { $0.id == id }) {
      waiting.remove(at: index).continuation.resume(returning: .failed)
    }
  }

  private func drain() {
    let now = Date()
    let jobs = waiting.sorted { $0.priority.rawValue < $1.priority.rawValue }
    waiting.removeAll(keepingCapacity: true)
    for job in jobs {
      let key = job.key
      let value = budgets[key, default: XTranslationBudget()].current(at: now)
      if let date = value.pause(for: job.priority) {
        job.continuation.resume(returning: .cooldown(until: date))
        continue
      }
      let count = running[key, default: 0]
      let serial = value.ahead == 0 || value.remaining == 1
      guard count < (serial ? 1 : 2), !job.reply || !replies.contains(key),
        job.priority != .prefetch || !speculative.contains(key)
      else {
        waiting.append(job)
        continue
      }
      running[key] = count + 1
      if job.reply { replies.insert(key) }
      if job.priority == .prefetch { speculative.insert(key) }
      job.continuation.resume(returning: nil)
    }
  }

  @discardableResult
  package func release(_ request: PostTranslationRequest, budget: XTranslationObservation? = nil)
    -> Date?
  {
    let key = Key(request)
    if let budget {
      let wasPaused = budgets[key]?.current(at: budget.received).blockedUntil != nil
      budgets[key, default: XTranslationBudget()].observe(
        limit: budget.limit, remaining: budget.remaining, reset: budget.reset,
        retry: budget.retry, limited: budget.limited, now: budget.received)
      if !wasPaused, let until = budgets[key]?.blockedUntil {
        events.yield(Pause(account: key.account, provider: key.provider, until: until))
      }
      save()
    }
    running[key, default: 1] -= 1
    if request.isReply { replies.remove(key) }
    if request.priority == .prefetch { speculative.remove(key) }
    drain()
    return budgets[key]?.current(at: Date()).blockedUntil
  }
}

package struct XTranslationObservation: Sendable {
  package let limit: Int?
  package let remaining: Int?
  package let reset: Date?
  package let retry: Date?
  package let limited: Bool
  package let received: Date

  package init(
    limit: Int?, remaining: Int?, reset: Date?, retry: Date?, limited: Bool, received: Date
  ) {
    self.limit = limit
    self.remaining = remaining
    self.reset = reset
    self.retry = retry
    self.limited = limited
    self.received = received
  }
}
