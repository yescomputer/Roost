#if DEBUG
  import RoostDomain
  import RoostIdentity
  import RoostNetworking
  import RoostTestSupport
  import Synchronization
  import Testing

  @testable import RoostLive

  /// Records cancellation without waking the loader, so the caller must exit independently.
  final class SharedReadCancellationGate: Sendable {
    private struct State {
      var released = false
      var waiting: [CheckedContinuation<Void, Never>] = []
    }
    private let state = Mutex(State())
    let cancelledStream: AsyncStream<Void>
    private let cancelledContinuation: AsyncStream<Void>.Continuation
    private let cancelCount = Mutex(0)

    init() {
      let pair = AsyncStream<Void>.makeStream()
      cancelledStream = pair.stream
      cancelledContinuation = pair.continuation
    }

    var cancellationSignals: Int { cancelCount.withLock { $0 } }

    func wait() async {
      await withTaskCancellationHandler {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
          let released = state.withLock { state in
            if state.released { return true }
            state.waiting.append(continuation)
            return false
          }
          if released { continuation.resume() }
        }
      } onCancel: {
        self.cancelCount.withLock { $0 += 1 }
        self.cancelledContinuation.yield(())
      }
    }

    func release() {
      let waiting = state.withLock { state in
        state.released = true
        let waiting = state.waiting
        state.waiting.removeAll()
        return waiting
      }
      for continuation in waiting { continuation.resume() }
    }
  }

  private func syntheticDetail(_ post: PostIdentity, text: String) -> ThreadPostDetail {
    ThreadPostDetail(
      post: post,
      author: UserIdentity(userID: "100001"),
      authorProtected: false,
      parent: nil,
      replyAuthor: nil,
      conversation: post,
      text: text,
      quoteEvidence: .null,
      communityID: nil,
      mediaIDs: [],
      mediaEvidence: nil,
      replyControl: .everyone,
      disclosure: .missing,
      mediaWarning: nil,
      managementAvailable: true)
  }

  @Suite(.serialized) struct SharedPostDetailsCancellationTests {
    private let owner = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)
    private let post = PostIdentity(postID: "SYNTHETIC-post")

    @Test(.timeLimit(.minutes(1)))
    func cancelledWaiterLeavesSharedDetailBeforeReleaseWhileAnotherCallerGetsResult() async throws {
      let shared = SharedPostDetails()
      let gate = SharedReadCancellationGate()
      defer { gate.release() }
      let entered = TestEvents<Int>()
      let calls = Mutex(0)
      var stats = await shared.observations().makeAsyncIterator()
      let read: @Sendable () async throws -> ThreadPostDetail = { [post] in
        let count = calls.withLock { count in
          count += 1
          return count
        }
        entered.send(count)
        if count == 1 { await gate.wait() }
        try Task.checkCancellation()
        return syntheticDetail(post, text: "SYNTHETIC-read-\(count)")
      }

      let first = Task { try await shared.detail(post, owner: owner, read: read) }
      #expect(try await entered.next() == 1)
      let second = Task { try await shared.detail(post, owner: owner, read: read) }
      while let current = await stats.next() {
        if current.flights == 1 && current.waiters == 2 { break }
      }

      first.cancel()
      await #expect(throws: CancellationError.self) { try await first.value }
      let afterCancel = await shared.statistics
      #expect(afterCancel.flights == 1 && afterCancel.waiters == 1)
      #expect(gate.cancellationSignals == 0)

      gate.release()
      #expect(try await second.value == syntheticDetail(post, text: "SYNTHETIC-read-1"))
      #expect(calls.withLock { $0 } == 1)
      #expect(gate.cancellationSignals == 0)

      let fresh = try await shared.detail(post, owner: owner, read: read)
      #expect(fresh == syntheticDetail(post, text: "SYNTHETIC-read-2"))
      #expect(calls.withLock { $0 } == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingAllWaitersCancelsUnderlyingDetailReadAndRecoversOnNextRead() async throws {
      let shared = SharedPostDetails()
      let gate = SharedReadCancellationGate()
      defer { gate.release() }
      let entered = TestEvents<Int>()
      let calls = Mutex(0)
      var stats = await shared.observations().makeAsyncIterator()
      var cancelled = gate.cancelledStream.makeAsyncIterator()
      let read: @Sendable () async throws -> ThreadPostDetail = { [post] in
        let count = calls.withLock { count in
          count += 1
          return count
        }
        entered.send(count)
        if count == 1 { await gate.wait() }
        try Task.checkCancellation()
        return syntheticDetail(post, text: "SYNTHETIC-read-\(count)")
      }

      let first = Task { try await shared.detail(post, owner: owner, read: read) }
      #expect(try await entered.next() == 1)
      let second = Task { try await shared.detail(post, owner: owner, read: read) }
      let third = Task { try await shared.detail(post, owner: owner, read: read) }
      while let current = await stats.next() {
        if current.flights == 1 && current.waiters == 3 { break }
      }

      first.cancel()
      second.cancel()
      third.cancel()
      await #expect(throws: CancellationError.self) { try await first.value }
      await #expect(throws: CancellationError.self) { try await second.value }
      await #expect(throws: CancellationError.self) { try await third.value }
      #expect(await cancelled.next() != nil)
      let cleared = await shared.statistics
      #expect(cleared.flights == 0 && cleared.waiters == 0)

      let recovered = try await shared.detail(post, owner: owner, read: read)
      #expect(recovered == syntheticDetail(post, text: "SYNTHETIC-read-2"))
      #expect(calls.withLock { $0 } == 2)

      gate.release()
      let finalStats = await shared.statistics
      #expect(finalStats.flights == 0 && finalStats.waiters == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func failedSharedReadAllowsRetryAndDifferentKeysStayIsolated() async throws {
      let shared = SharedPostDetails()
      let failureGate = SharedReadCancellationGate()
      defer { failureGate.release() }
      let entered = TestEvents<Int>()
      let calls = Mutex(0)
      var stats = await shared.observations().makeAsyncIterator()
      let read: @Sendable () async throws -> ThreadPostDetail = { [post] in
        let count = calls.withLock { count in
          count += 1
          return count
        }
        entered.send(count)
        if count == 1 {
          await failureGate.wait()
          throw ThreadDetailError.unconfirmed
        }
        return syntheticDetail(post, text: "SYNTHETIC-recovered-\(count)")
      }

      let failingA = Task { try await shared.detail(post, owner: owner, read: read) }
      #expect(try await entered.next() == 1)
      let failingB = Task { try await shared.detail(post, owner: owner, read: read) }
      while let current = await stats.next() {
        if current.flights == 1 && current.waiters == 2 { break }
      }
      failureGate.release()
      await #expect(throws: ThreadDetailError.unconfirmed) { try await failingA.value }
      await #expect(throws: ThreadDetailError.unconfirmed) { try await failingB.value }
      #expect(calls.withLock { $0 } == 1)

      let recovered = try await shared.detail(post, owner: owner, read: read)
      #expect(recovered == syntheticDetail(post, text: "SYNTHETIC-recovered-2"))
      #expect(calls.withLock { $0 } == 2)

      let gateA = SharedReadCancellationGate()
      let gateB = SharedReadCancellationGate()
      defer {
        gateA.release()
        gateB.release()
      }
      let otherPost = PostIdentity(postID: "SYNTHETIC-other-post")
      var cancelledA = gateA.cancelledStream.makeAsyncIterator()
      let taskA = Task {
        try await shared.detail(post, owner: owner) { [post] in
          await gateA.wait()
          try Task.checkCancellation()
          return syntheticDetail(post, text: "SYNTHETIC-a")
        }
      }
      let taskB = Task {
        try await shared.detail(otherPost, owner: owner) {
          await gateB.wait()
          try Task.checkCancellation()
          return syntheticDetail(otherPost, text: "SYNTHETIC-b")
        }
      }
      while let current = await stats.next() {
        if current.flights == 2 && current.waiters == 2 { break }
      }
      taskA.cancel()
      await #expect(throws: CancellationError.self) { try await taskA.value }
      #expect(await cancelledA.next() != nil)
      #expect(gateB.cancellationSignals == 0)
      gateB.release()
      #expect(try await taskB.value == syntheticDetail(otherPost, text: "SYNTHETIC-b"))
      #expect(gateB.cancellationSignals == 0)
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func liveSharedVerifierLetsCancelledSectionExitAndRecoversAfterSheetClose() async throws {
      let s = try await PostActionsTestSystem.make()
      defer { s.base.close() }
      let gate1 = SharedReadCancellationGate()
      let gate2 = SharedReadCancellationGate()
      defer {
        gate1.release()
        gate2.release()
      }
      let entered = TestEvents<Int>()
      await s.transport.configureAfterRead { _, count in
        entered.send(count)
        if count == 1 {
          await gate1.wait()
          try Task.checkCancellation()
        } else if count == 2 {
          await gate2.wait()
          try Task.checkCancellation()
        }
      }

      let verifier = LiveThreadPostVerifier(
        context: s.context, kind: "post-management-detail", scope: .page, sharing: true)
      let owner = s.base.owner
      let post = PostIdentity(postID: "SYNTHETIC-post")
      var stats = try #require(await verifier.debugSharedFlights()).makeAsyncIterator()

      let cancelledSection = Task { try await verifier.detail(post, owner: owner) }
      #expect(try await entered.next() == 1)
      let liveSection = Task { try await verifier.detail(post, owner: owner) }
      while let current = await stats.next() {
        if current.flights == 1 && current.waiters == 2 { break }
      }

      cancelledSection.cancel()
      await #expect(throws: CancellationError.self) { try await cancelledSection.value }
      let remainingStats = try #require(await verifier.debugSharedStatistics())
      #expect(remainingStats.flights == 1 && remainingStats.waiters == 1)
      #expect(gate1.cancellationSignals == 0)

      gate1.release()
      let sharedDetail = try await liveSection.value
      #expect(sharedDetail.post == post)
      #expect(await s.transport.readCount == 1)
      #expect(gate1.cancellationSignals == 0)

      var cancelled2 = gate2.cancelledStream.makeAsyncIterator()
      let closingA = Task { try await verifier.detail(post, owner: owner) }
      #expect(try await entered.next() == 2)
      let closingB = Task { try await verifier.detail(post, owner: owner) }
      while let current = await stats.next() {
        if current.flights == 1 && current.waiters == 2 { break }
      }

      closingA.cancel()
      closingB.cancel()
      await #expect(throws: CancellationError.self) { try await closingA.value }
      await #expect(throws: CancellationError.self) { try await closingB.value }
      #expect(await cancelled2.next() != nil)
      let closedStats = try #require(await verifier.debugSharedStatistics())
      #expect(closedStats.flights == 0 && closedStats.waiters == 0)

      let reopened = try await verifier.detail(post, owner: owner)
      #expect(reopened.post == post)
      #expect(await s.transport.readCount == 3)
      gate2.release()
    }
  }
#endif
