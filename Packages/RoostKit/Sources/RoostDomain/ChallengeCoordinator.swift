public import Foundation
public import RoostIdentity

/// The only results of a human-verification bridge. Network timeouts never produce these.
public enum ChallengeOutcome: String, Sendable, Equatable { case completed, cancelled, timedOut }

public enum ChallengeError: Error, Sendable, Equatable { case invalidTarget, invalidPolicy }

/// A verification page waiting for a person. It opens the challenged origin's root page in the
/// account's own web context, or X's canonical account-confirmation page for that checkpoint;
/// the API request itself is never replayed in the browser.
public struct ChallengePresentation: Sendable, Hashable, Identifiable {
  public let id: UUID
  public let account: AccountRef
  public let page: URL
  public var confirmsAccount: Bool { page.path == "/account/access" }
}

public struct ChallengePolicy: Sendable {
  /// Candidate total wait for one page; it is independent of every request timeout.
  public let budget: Duration
  public init(budget: Duration) throws(ChallengeError) {
    guard budget > .zero else { throw .invalidPolicy }
    self.budget = budget
  }
  private init(standard budget: Duration) { self.budget = budget }
  public static let standard = ChallengePolicy(standard: .seconds(300))
}

/// Serializes verification per account. Concurrent waiters share one page; closing it or letting
/// its budget elapse ends every waiter at once, and cancelling the last waiter closes the page.
public actor ChallengeCoordinator {
  private struct Pending {
    let presentation: ChallengePresentation
    var waiters: [UUID: CheckedContinuation<ChallengeOutcome, Never>]
    var deadline: Task<Void, Never>?
  }
  private let policy: ChallengePolicy
  private let sleep: @Sendable (Duration) async throws -> Void
  /// Active presentation at index 0, followed by distinct queued pages for the same session.
  private var pending: [AccountID: [Pending]] = [:]
  private var subscribers: [UUID: AsyncStream<[ChallengePresentation]>.Continuation] = [:]

  public init(
    policy: ChallengePolicy = .standard,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) {
    self.policy = policy
    self.sleep = sleep
  }

  public static func page(for challenged: URL) throws(ChallengeError) -> URL {
    guard var components = URLComponents(url: challenged, resolvingAgainstBaseURL: false),
      components.scheme?.lowercased() == "https", let host = components.host, !host.isEmpty,
      components.user == nil, components.password == nil
    else { throw .invalidTarget }
    let normalizedHost = host.lowercased()
    let standardPort = components.port == nil || components.port == 443
    if standardPort, ["api.x.com", "upload.x.com"].contains(normalizedHost) {
      components.host = "x.com"
      components.path = "/"
      components.query = nil
      components.fragment = nil
      guard let page = components.url else { throw .invalidTarget }
      return page
    }
    let accountCheckpoint =
      normalizedHost == "x.com"
      && standardPort
      && components.percentEncodedPath == "/account/access"
    components.path = accountCheckpoint ? "/account/access" : "/"
    components.query = nil
    components.fragment = nil
    guard let page = components.url else { throw .invalidTarget }
    return page
  }

  /// Waits until a person completes or closes the account's verification page, or its budget
  /// elapses. Throws `CancellationError` when the calling task gives up its wait.
  public func resolve(account: AccountRef, challenged url: URL) async throws -> ChallengeOutcome {
    let page = try Self.page(for: url)
    let waiter = UUID()
    let outcome = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        enqueue(waiter, continuation: continuation, account: account, page: page)
      }
    } onCancel: {
      Task { await self.leave(waiter, account: account.id) }
    }
    try Task.checkCancellation()
    return outcome
  }

  public func presentations() -> AsyncStream<[ChallengePresentation]> {
    let id = UUID()
    let pair = AsyncStream<[ChallengePresentation]>.makeStream(
      bufferingPolicy: .bufferingNewest(1))
    subscribers[id] = pair.continuation
    pair.continuation.yield(current)
    pair.continuation.onTermination = { [weak self] _ in
      Task { await self?.removeSubscriber(id) }
    }
    return pair.stream
  }

  func waiterCount(for account: AccountID) -> Int {
    pending[account]?.reduce(0) { $0 + $1.waiters.count } ?? 0
  }

  public func complete(_ id: UUID) { finish(id, .completed) }
  public func cancel(_ id: UUID) { finish(id, .cancelled) }

  private var current: [ChallengePresentation] {
    pending.values.compactMap(\.first?.presentation)
      .sorted { $0.account.id.userID < $1.account.id.userID }
  }

  private func removeSubscriber(_ id: UUID) { subscribers.removeValue(forKey: id) }
  private func publish() {
    let value = current
    for continuation in subscribers.values { continuation.yield(value) }
  }

  private func startDeadline(for id: UUID) -> Task<Void, Never> {
    Task { [weak self, sleep, budget = policy.budget] in
      do { try await sleep(budget) } catch { return }
      await self?.finish(id, .timedOut)
    }
  }

  private func enqueue(
    _ waiter: UUID, continuation: CheckedContinuation<ChallengeOutcome, Never>,
    account: AccountRef, page: URL
  ) {
    if Task.isCancelled {
      continuation.resume(returning: .cancelled)
      return
    }
    if var queue = pending[account.id], let active = queue.first {
      let owner = active.presentation.account.sessionGeneration
      if owner == account.sessionGeneration {
        if let index = queue.firstIndex(where: { $0.presentation.page == page }) {
          queue[index].waiters[waiter] = continuation
          pending[account.id] = queue
          return
        }
        let presentation = ChallengePresentation(id: UUID(), account: account, page: page)
        queue.append(
          Pending(presentation: presentation, waiters: [waiter: continuation], deadline: nil))
        pending[account.id] = queue
        return
      }
      if owner > account.sessionGeneration {
        // An older session cannot take over or close the newer session's page.
        continuation.resume(returning: .cancelled)
        return
      }
      pending.removeValue(forKey: account.id)
      for entry in queue {
        entry.deadline?.cancel()
        for existingWaiter in entry.waiters.values { existingWaiter.resume(returning: .cancelled) }
      }
    }
    let presentation = ChallengePresentation(id: UUID(), account: account, page: page)
    let entry = Pending(
      presentation: presentation, waiters: [waiter: continuation],
      deadline: startDeadline(for: presentation.id))
    pending[account.id] = [entry]
    publish()
  }

  private func leave(_ waiter: UUID, account: AccountID) {
    guard var queue = pending[account],
      let index = queue.firstIndex(where: { $0.waiters[waiter] != nil }),
      let continuation = queue[index].waiters.removeValue(forKey: waiter)
    else { return }
    continuation.resume(returning: .cancelled)
    if queue[index].waiters.isEmpty {
      if index == 0 {
        let id = queue[0].presentation.id
        pending[account] = queue
        finish(id, .cancelled)
      } else {
        queue.remove(at: index)
        pending[account] = queue
      }
    } else {
      pending[account] = queue
    }
  }

  private func finish(_ id: UUID, _ outcome: ChallengeOutcome) {
    guard let key = pending.first(where: { $0.value.first?.presentation.id == id })?.key,
      var queue = pending[key], !queue.isEmpty
    else { return }
    let finished = queue.removeFirst()
    finished.deadline?.cancel()
    if queue.isEmpty {
      pending.removeValue(forKey: key)
    } else {
      queue[0].deadline = startDeadline(for: queue[0].presentation.id)
      pending[key] = queue
    }
    for continuation in finished.waiters.values { continuation.resume(returning: outcome) }
    publish()
  }
}
