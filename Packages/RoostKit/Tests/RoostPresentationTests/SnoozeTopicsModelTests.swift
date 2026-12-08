import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostPlatform
import RoostProtocol
import RoostUI
import Testing

private actor TopicDirectory: SnoozeTopicSource {
  private let delayed: AccountID?
  private let fails: Bool
  private var continuation: CheckedContinuation<Void, Never>?
  private let entered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
  init(delayed: AccountID? = nil, fails: Bool = false) {
    self.delayed = delayed
    self.fails = fails
  }
  func started() -> AsyncStream<Void> { entered.stream }
  func release() {
    continuation?.resume()
    continuation = nil
  }
  func read(owner: AccountRef) async throws -> [SnoozeTopic] {
    if owner.id == delayed {
      await withCheckedContinuation {
        continuation = $0
        entered.continuation.yield(())
      }
    }
    if fails { throw SnoozeTopicSourceError.unconfigured }
    return [SnoozeTopic(id: owner.id.userID, label: "Synthetic", iconName: "synthetic")]
  }
}

struct SnoozeTopicsModelTests {
  @Test(.timeLimit(.minutes(1))) @MainActor
  func aLateDirectoryCannotReplaceTheNewAccountsChoices() async throws {
    let a = AccountRef(id: AccountID(userID: "A"), sessionGeneration: 1)
    let b = AccountRef(id: AccountID(userID: "B"), sessionGeneration: 1)
    let source = TopicDirectory(delayed: a.id)
    let modelA = SnoozeTopicsModel(source: source, owner: a)
    var events = await source.started().makeAsyncIterator()
    let old = Task { await modelA.load(owner: a) }
    _ = await events.next()
    #expect(modelA.state == .loading && modelA.topics.isEmpty)
    modelA.invalidate()
    let modelB = SnoozeTopicsModel(source: source, owner: b)
    await modelB.load(owner: b)
    #expect(modelB.state == .ready && modelB.topics.map(\.id) == ["B"])
    await source.release()
    await old.value
    #expect(modelA.topics.isEmpty && modelB.owner == b && modelB.topics.map(\.id) == ["B"])
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func cancellationDiscardsDirectoryEvenWhenTheSourceIgnoresIt() async throws {
    let owner = AccountRef(id: AccountID(userID: "A"), sessionGeneration: 1)
    let source = TopicDirectory(delayed: owner.id)
    let model = SnoozeTopicsModel(source: source, owner: owner)
    var events = await source.started().makeAsyncIterator()
    let task = Task { await model.load(owner: owner) }
    _ = await events.next()
    task.cancel()
    await source.release()
    await task.value
    #expect(model.state == .idle && model.topics.isEmpty)
  }

  @Test @MainActor func aDirectoryFailureDoesNotBecomeAnEmptySuccessfulCatalog() async {
    let owner = AccountRef(id: AccountID(userID: "A"), sessionGeneration: 1)
    let model = SnoozeTopicsModel(source: TopicDirectory(fails: true), owner: owner)
    await model.load(owner: owner)
    #expect(model.state == .failed && model.topics.isEmpty)
  }

  @Test @MainActor func aReadyCatalogIsReusedOnlyWithinTheSameAccountSession() async {
    let source = CountingTopicDirectory()
    let first = AccountRef(id: AccountID(userID: "A"), sessionGeneration: 1)
    let model = SnoozeTopicsModel(source: source, owner: first)
    await model.loadIfNeeded(owner: first)
    await model.loadIfNeeded(owner: first)
    #expect(model.state == .ready && model.topics.map(\.id) == ["A"])
    #expect(await source.reads == 1)
    // Retry is explicit and always reads.
    await model.load(owner: first)
    #expect(await source.reads == 2)
    // A new session of the same account and another account use fresh per-scope models.
    let relogin = AccountRef(id: first.id, sessionGeneration: 2)
    let reloginModel = SnoozeTopicsModel(source: source, owner: relogin)
    await reloginModel.loadIfNeeded(owner: relogin)
    let reloginReads = await source.reads
    #expect(reloginModel.owner == relogin && reloginReads == 3)
    let other = AccountRef(id: AccountID(userID: "B"), sessionGeneration: 1)
    let otherModel = SnoozeTopicsModel(source: source, owner: other)
    await otherModel.loadIfNeeded(owner: other)
    let otherReads = await source.reads
    #expect(otherModel.topics.map(\.id) == ["B"] && otherReads == 4)
  }

  @Test @MainActor func aFailedCatalogIsReadAgainWhenThePageOpensAgain() async {
    let source = CountingTopicDirectory(failures: 1)
    let owner = AccountRef(id: AccountID(userID: "A"), sessionGeneration: 1)
    let model = SnoozeTopicsModel(source: source, owner: owner)
    await model.loadIfNeeded(owner: owner)
    #expect(model.state == .failed)
    await model.loadIfNeeded(owner: owner)
    let reads = await source.reads
    #expect(model.state == .ready && reads == 2)
  }
}

private actor CountingTopicDirectory: SnoozeTopicSource {
  private(set) var reads = 0
  private var failures: Int
  init(failures: Int = 0) { self.failures = failures }
  func read(owner: AccountRef) async throws -> [SnoozeTopic] {
    reads += 1
    if failures > 0 {
      failures -= 1
      throw SnoozeTopicSourceError.unconfigured
    }
    return [SnoozeTopic(id: owner.id.userID, label: "Synthetic", iconName: "synthetic")]
  }
}
