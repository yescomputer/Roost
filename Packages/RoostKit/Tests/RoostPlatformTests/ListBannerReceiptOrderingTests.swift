import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import Synchronization
import Testing

private actor BannerSigningBoundary: TransactionStamping {
  let operation: String
  let entered = TestEvents<Void>()
  let release = TestSuspension()
  init(_ operation: String) { self.operation = operation }
  func refresh(owner: AccountRef, profile: BrowserProfile) async throws {}
  func discard(_ account: AccountID) async {}
  func header(method: String, url: URL, owner: AccountRef, profile: BrowserProfile) async throws
    -> String
  {
    if url.lastPathComponent == operation {
      entered.send(())
      try await release.wait()
    }
    return "SYNTHETIC"
  }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct ListBannerReceiptOrderingTests {
  func source(_ s: SearchListMutationSystem, stamp: any TransactionStamping) throws
    -> LiveListBanners
  {
    let material = PostActionTestMaterial(.none)
    material.ready.withLock { $0 = true }
    let context = LiveRequestContext(
      service: s.base.accounts,
      pipeline: RequestPipeline(
        transport: s.transport, scheduler: try RequestScheduler(maximumRequests: 100)),
      webClient: material, transactions: stamp)
    return LiveListBanners(context: context, journal: s.journal, wait: try ProcessingWaitPolicy())
  }
  @Test(arguments: [false, true], [false, true])
  func aMatchingGETDispatchedBeforeFinalWriteCannotRemoveItsUnknownReceipt(
    _ remove: Bool, _ explicitFresh: Bool
  ) async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let op = remove ? "DeleteListBanner" : "EditListBanner"
    await s.transport.setMedia(remove ? "SYNTHETIC-original" : nil)
    let stamp = BannerSigningBoundary(op)
    let live = try source(s, stamp: stamp)
    let file = remove ? nil : try SyntheticPhotoFixture.banner(in: s.base.root)
    await s.transport.configure(after: { operation, _ in
      if operation == op {
        await s.transport.setMedia("SYNTHETIC-other-client")
        throw URLError(.timedOut)
      }
    })
    let write = Task {
      await live.changeBanner(file, listID: "SYNTHETIC-list", owner: s.base.owner)
    }
    _ = try await stamp.entered.next()
    #expect(
      try await live.pending(listID: "SYNTHETIC-list", owner: s.base.owner)?.writePrepared == true)
    await s.transport.setMedia(remove ? nil : "SYNTHETIC-media")
    await s.transport.arm("ListByRestId")
    let old = Task {
      try await live.read("SYNTHETIC-list", owner: s.base.owner, fresh: explicitFresh)
    }
    _ = try await s.transport.held.next()
    await s.transport.setMedia("SYNTHETIC-other-client")
    stamp.release.release()
    let result = await write.value
    #expect(result.dispatched && result.outcome == .unknown)
    s.transport.release.release()
    _ = try await old.value
    #expect(try await live.pending(listID: "SYNTHETIC-list", owner: s.base.owner) != nil)
    await s.transport.configure()
    let current = try await live.read("SYNTHETIC-list", owner: s.base.owner, fresh: true)
    guard case .custom(let mediaID, _) = current.value.banner else {
      Issue.record("A stale GET hid the other client's current banner")
      return
    }
    #expect(mediaID == "SYNTHETIC-other-client")
    #expect(try await live.pending(listID: "SYNTHETIC-list", owner: s.base.owner) != nil)
    let writes = await s.transport.writes.count
    _ = try await live.useCurrent(listID: "SYNTHETIC-list", owner: s.base.owner)
    #expect(try await live.pending(listID: "SYNTHETIC-list", owner: s.base.owner) == nil)
    #expect(await s.transport.writes.count == writes)
  }
  @Test(arguments: [false, true])
  func anotherServiceCannotClearAPreparedReceiptBeforeItsFinalDispatch(_ remove: Bool) async throws
  {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let op = remove ? "DeleteListBanner" : "EditListBanner"
    await s.transport.setMedia(remove ? "SYNTHETIC-original" : nil)
    let stamp = BannerSigningBoundary(op)
    let first = try source(s, stamp: stamp)
    let second = try source(
      s, stamp: BrowserMaterialCache(generator: PostActionTestTransactions(fault: .none)))
    let file = remove ? nil : try SyntheticPhotoFixture.banner(in: s.base.root)
    let write = Task {
      await first.changeBanner(file, listID: "SYNTHETIC-list", owner: s.base.owner)
    }
    _ = try await stamp.entered.next()
    await s.transport.setMedia(remove ? nil : "SYNTHETIC-media")
    _ = try await second.read("SYNTHETIC-list", owner: s.base.owner, fresh: true)
    #expect(try await first.pending(listID: "SYNTHETIC-list", owner: s.base.owner) != nil)
    stamp.release.release()
    #expect(await write.value.outcome == .confirmed(.ack))
  }
  @Test(arguments: [false, true])
  func aFreshGETAfterFinalDispatchCanConfirmEvenWhenItPrecedesUnknown(_ remove: Bool) async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let op = remove ? "DeleteListBanner" : "EditListBanner"
    await s.transport.setMedia(remove ? "SYNTHETIC-original" : nil)
    let entered = TestEvents<Void>()
    let release = TestSuspension()
    await s.transport.configure(after: { operation, _ in
      if operation == op {
        entered.send(())
        try await release.wait()
        throw URLError(.timedOut)
      }
    })
    let live = try source(
      s, stamp: BrowserMaterialCache(generator: PostActionTestTransactions(fault: .none)))
    let file = remove ? nil : try SyntheticPhotoFixture.banner(in: s.base.root)
    let write = Task {
      await live.changeBanner(file, listID: "SYNTHETIC-list", owner: s.base.owner)
    }
    _ = try await entered.next()
    await s.transport.arm("ListByRestId")
    let read = Task { try await live.read("SYNTHETIC-list", owner: s.base.owner, fresh: true) }
    _ = try await s.transport.held.next()
    release.release()
    #expect(await write.value.outcome == .unknown)
    s.transport.release.release()
    _ = try await read.value
    #expect(try await live.pending(listID: "SYNTHETIC-list", owner: s.base.owner) == nil)
  }
}
