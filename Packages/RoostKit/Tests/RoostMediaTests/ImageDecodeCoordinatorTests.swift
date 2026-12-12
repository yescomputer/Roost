import CoreGraphics
import Foundation
import RoostIdentity
import RoostNetworking
import Testing

@testable import RoostMedia

private actor DecodeGate: ImageDecoding {
  private var pending: [Int: CheckedContinuation<Void, Never>] = [:]
  private let events = AsyncStream<Int>.makeStream(bufferingPolicy: .unbounded)
  private(set) var calls = 0
  private(set) var maximumActive = 0
  private var active = 0
  private(set) var markers: [Int: UInt8] = [:]
  func started() -> AsyncStream<Int> { events.stream }
  func decode(_ data: Data, maximumDimension: Int, limits: ImageLimits) async throws -> DecodedImage
  {
    calls += 1
    let id = calls
    markers[id] = data.first
    active += 1
    maximumActive = max(maximumActive, active)
    await withCheckedContinuation {
      pending[id] = $0
      events.continuation.yield(id)
    }
    active -= 1
    if data.first == 0 { throw URLError(.cannotDecodeContentData) }
    // Deliberately ignores cancellation, as a synchronous ImageIO operation can do.
    let bitmap = try #require(
      unsafe CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    return try DecodedImage(
      image: #require(bitmap.makeImage()), sourceWidth: 1, sourceHeight: 1,
      requestedMaximumDimension: maximumDimension)
  }
  func finish(_ id: Int) { pending.removeValue(forKey: id)?.resume() }
}

@Suite(.timeLimit(.minutes(1))) struct ImageDecodeCoordinatorTests {
  @Test func aFailedDecodeReleasesItsSlotAndStartsTheNextImage() async throws {
    let decoder = DecodeGate()
    let coordinator = ImageDecodeCoordinator(decoder: decoder, limits: ImageLimits())
    var events = await decoder.started().makeAsyncIterator()
    let observations = await coordinator.observations()
    let failed = start(coordinator, marker: 0)
    #expect(await events.next() == 1)
    let retained = start(coordinator, marker: 2)
    #expect(await events.next() == 2)
    let queued = start(coordinator, marker: 3)
    for await state in observations where state.queued == 1 { break }
    await decoder.finish(1)
    await #expect(throws: URLError.self) { try await failed.value }
    #expect(await events.next() == 3)
    await decoder.finish(2)
    await decoder.finish(3)
    _ = try await retained.value
    _ = try await queued.value
    for await state in observations where state.running == 0 {
      #expect(state.queued == 0 && state.consumers == 0)
      break
    }
    #expect(await decoder.maximumActive == 2)
  }
  /// Each marker stands for different bytes, which a cache variant only gets under its own key.
  private func start(
    _ coordinator: ImageDecodeCoordinator, marker: UInt8 = 1, resource: String = "image",
    variant: String? = nil, dimension: Int = 32, owner: AccountRef? = nil, revision: UInt64? = nil,
    priority: NetworkPriority = .normal, origin: ImageDecodeCoordinator.Origin = .cached(1)
  ) -> Task<DecodedImage, any Error> {
    let access: ImageAccess = owner.map(ImageAccess.account) ?? .publicResource
    let credential = owner.flatMap { owner in
      revision.map { CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: $0) }
    }
    let key = MediaByteKey(
      scope: owner.map { .account($0.id) } ?? .publicResource, resource: resource,
      variant: variant ?? "original-\(marker)")
    return Task {
      try await coordinator.decode(
        Data([marker]), maximumDimension: dimension, access: access, credential: credential,
        resource: key, priority: priority, origin: origin)
    }
  }

  @Test func networkBytesNeverJoinADecodeOfCachedBytes() async throws {
    let decoder = DecodeGate()
    let coordinator = ImageDecodeCoordinator(decoder: decoder, limits: ImageLimits())
    var events = await decoder.started().makeAsyncIterator()
    let first = start(coordinator)
    #expect(await events.next() == 1)
    let network = start(coordinator, origin: .network(UUID()))
    #expect(await events.next() == 2)
    await decoder.finish(1)
    await decoder.finish(2)
    _ = try await first.value
    _ = try await network.value
    #expect(await decoder.calls == 2)
  }

  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func differentByteGenerationsOfTheSameLengthNeverShareADecode(network: Bool) async throws {
    let decoder = DecodeGate()
    let coordinator = ImageDecodeCoordinator(decoder: decoder, limits: ImageLimits())
    var events = await decoder.started().makeAsyncIterator()
    let first = start(
      coordinator, marker: 1, variant: "shared", origin: network ? .network(UUID()) : .cached(1))
    #expect(await events.next() == 1)
    let second = start(
      coordinator, marker: 2, variant: "shared", origin: network ? .network(UUID()) : .cached(2))
    #expect(await events.next() == 2)
    #expect(await decoder.markers[1] == 1)
    #expect(await decoder.markers[2] == 2)
    await decoder.finish(1)
    await decoder.finish(2)
    _ = try await first.value
    _ = try await second.value
    #expect(await decoder.calls == 2)
  }

  @Test func consumersFromTheSameNetworkTransferShareOneDecode() async throws {
    let decoder = DecodeGate()
    let coordinator = ImageDecodeCoordinator(decoder: decoder, limits: ImageLimits())
    var events = await decoder.started().makeAsyncIterator()
    let observations = await coordinator.observations()
    let transfer = UUID()
    let first = start(coordinator, marker: 1, variant: "shared", origin: .network(transfer))
    #expect(await events.next() == 1)
    let second = start(coordinator, marker: 1, variant: "shared", origin: .network(transfer))
    for await state in observations where state.consumers == 2 { break }
    #expect(await decoder.calls == 1)
    await decoder.finish(1)
    _ = try await first.value
    _ = try await second.value
    #expect(await decoder.calls == 1)
  }

  @Test func twoSlotsKeepPriorityAndAnInteractiveConsumerPromotesSharedQueuedWork() async throws {
    let decoder = DecodeGate()
    let coordinator = ImageDecodeCoordinator(decoder: decoder, limits: ImageLimits())
    var events = await decoder.started().makeAsyncIterator()
    let observations = await coordinator.observations()
    let first = start(coordinator, marker: 1)
    #expect(await events.next() == 1)
    let second = start(coordinator, marker: 2)
    #expect(await events.next() == 2)
    let prefetch = start(coordinator, marker: 3, priority: .background)
    for await state in observations where state.queued == 1 { break }
    let promoted = start(coordinator, marker: 4, priority: .background)
    for await state in observations where state.queued == 2 { break }
    let interactive = start(coordinator, marker: 4, priority: .interactive)
    for await state in observations where state.consumers == 5 { break }
    #expect(await decoder.calls == 2)
    await decoder.finish(1)
    #expect(await events.next() == 3)
    #expect(await decoder.markers[3] == 4)
    await decoder.finish(2)
    #expect(await events.next() == 4)
    #expect(await decoder.markers[4] == 3)
    await decoder.finish(3)
    await decoder.finish(4)
    for task in [first, second, prefetch, promoted, interactive] { _ = try await task.value }
    #expect(await decoder.calls == 4)
    #expect(await decoder.maximumActive == 2)
  }

  @Test func consumersCancelIndependentlyAndAbandonedNativeWorkKeepsItsSlot() async throws {
    let decoder = DecodeGate()
    let coordinator = ImageDecodeCoordinator(decoder: decoder, limits: ImageLimits())
    var events = await decoder.started().makeAsyncIterator()
    let observations = await coordinator.observations()
    let first = start(coordinator)
    #expect(await events.next() == 1)
    let shared = start(coordinator)
    for await state in observations where state.consumers == 2 { break }
    first.cancel()
    await #expect(throws: CancellationError.self) { try await first.value }
    #expect(await decoder.calls == 1)
    shared.cancel()
    await #expect(throws: CancellationError.self) { try await shared.value }
    let replacement = start(coordinator)
    #expect(await events.next() == 2)
    let queued = start(coordinator, marker: 2)
    for await state in observations where state.queued == 1 { break }
    #expect(await decoder.calls == 2)
    await decoder.finish(1)
    #expect(await events.next() == 3)
    // Finishing the abandoned job must not remove or complete its same-key replacement.
    for await state in observations where state.running == 2 && state.consumers == 2 { break }
    await decoder.finish(2)
    await decoder.finish(3)
    _ = try await replacement.value
    _ = try await queued.value
    #expect(await decoder.maximumActive == 2)
  }

  @Test(arguments: [0, 1, 2, 3])
  func resourcesDimensionsCredentialsAndSessionsNeverShareARepresentation(change: Int) async throws
  {
    let decoder = DecodeGate()
    let coordinator = ImageDecodeCoordinator(decoder: decoder, limits: ImageLimits())
    var events = await decoder.started().makeAsyncIterator()
    let owner = AccountRef(id: AccountID(userID: "decode-reader"), sessionGeneration: 1)
    let first = start(coordinator, owner: owner, revision: 1)
    #expect(await events.next() == 1)
    let second = start(
      coordinator, resource: change == 0 ? "different-resource" : "image",
      dimension: change == 1 ? 64 : 32,
      owner: change == 3 ? AccountRef(id: owner.id, sessionGeneration: 2) : owner,
      revision: change == 2 ? 2 : 1)
    #expect(await events.next() == 2)
    await decoder.finish(1)
    await decoder.finish(2)
    _ = try await first.value
    _ = try await second.value
    #expect(await decoder.calls == 2)
  }

  @Test func cancellingTheLastQueuedConsumerDoesNotStartItsDecoder() async throws {
    let decoder = DecodeGate()
    let coordinator = ImageDecodeCoordinator(decoder: decoder, limits: ImageLimits())
    var events = await decoder.started().makeAsyncIterator()
    let observations = await coordinator.observations()
    let first = start(coordinator, marker: 1)
    #expect(await events.next() == 1)
    let second = start(coordinator, marker: 2)
    #expect(await events.next() == 2)
    let queued = start(coordinator, marker: 3)
    for await state in observations where state.queued == 1 { break }
    queued.cancel()
    await #expect(throws: CancellationError.self) { try await queued.value }
    await decoder.finish(1)
    await decoder.finish(2)
    _ = try await first.value
    _ = try await second.value
    #expect(await decoder.calls == 2)
  }

  @Test func clearingOneAccountCancelsItsWorkWithoutCancellingAnotherAccount() async throws {
    let decoder = DecodeGate()
    let coordinator = ImageDecodeCoordinator(decoder: decoder, limits: ImageLimits())
    var events = await decoder.started().makeAsyncIterator()
    let observations = await coordinator.observations()
    let owner = AccountRef(id: AccountID(userID: "first"), sessionGeneration: 1)
    let other = AccountRef(id: AccountID(userID: "second"), sessionGeneration: 1)
    let first = start(coordinator, owner: owner)
    #expect(await events.next() == 1)
    let second = start(coordinator, marker: 2, owner: owner)
    #expect(await events.next() == 2)
    let retained = start(coordinator, owner: other)
    for await state in observations where state.queued == 1 { break }
    await coordinator.invalidate(scope: .account(owner.id))
    await #expect(throws: CancellationError.self) { try await first.value }
    await #expect(throws: CancellationError.self) { try await second.value }
    await decoder.finish(1)
    #expect(await events.next() == 3)
    await decoder.finish(2)
    await decoder.finish(3)
    _ = try await retained.value
    #expect(await decoder.maximumActive == 2)
  }

  @Test func samePriorityJobsStartInOriginalEnqueueOrderAndDemotedSharedWorkKeepsItsPlace()
    async throws
  {
    let decoder = DecodeGate()
    let coordinator = ImageDecodeCoordinator(decoder: decoder, limits: ImageLimits())
    var events = await decoder.started().makeAsyncIterator()
    let observations = await coordinator.observations()
    let first = start(coordinator, marker: 1)
    #expect(await events.next() == 1)
    let second = start(coordinator, marker: 2)
    #expect(await events.next() == 2)
    let firstBackground = start(coordinator, marker: 3, priority: .background)
    for await state in observations where state.queued == 1 { break }
    let secondBackground = start(coordinator, marker: 4, priority: .background)
    for await state in observations where state.queued == 2 { break }
    let thirdBackground = start(coordinator, marker: 5, priority: .background)
    for await state in observations where state.queued == 3 { break }
    let promoted = start(coordinator, marker: 4, priority: .interactive)
    for await state in observations where state.consumers == 6 { break }
    let laterInteractive = start(coordinator, marker: 6, priority: .interactive)
    for await state in observations where state.queued == 4 && state.consumers == 7 { break }
    promoted.cancel()
    await #expect(throws: CancellationError.self) { try await promoted.value }
    for await state in observations where state.consumers == 6 {
      #expect(state.queued == 4)
      break
    }
    await decoder.finish(1)
    #expect(await events.next() == 3)
    #expect(await decoder.markers[3] == 6)
    await decoder.finish(2)
    #expect(await events.next() == 4)
    #expect(await decoder.markers[4] == 3)
    await decoder.finish(3)
    #expect(await events.next() == 5)
    #expect(await decoder.markers[5] == 4)
    await decoder.finish(4)
    #expect(await events.next() == 6)
    #expect(await decoder.markers[6] == 5)
    await decoder.finish(5)
    await decoder.finish(6)
    for task in [
      first, second, firstBackground, secondBackground, thirdBackground, laterInteractive,
    ] {
      _ = try await task.value
    }
    for await state in observations where state.running == 0 {
      #expect(state.queued == 0 && state.consumers == 0)
      break
    }
    #expect(await decoder.calls == 6)
    #expect(await decoder.maximumActive == 2)
  }

  @Test func promotedSharedWorkBeatsLaterInteractiveWorkWhileAnyInteractiveConsumerRemains()
    async throws
  {
    let decoder = DecodeGate()
    let coordinator = ImageDecodeCoordinator(decoder: decoder, limits: ImageLimits())
    var events = await decoder.started().makeAsyncIterator()
    let observations = await coordinator.observations()
    let first = start(coordinator, marker: 1)
    #expect(await events.next() == 1)
    let second = start(coordinator, marker: 2)
    #expect(await events.next() == 2)
    let promotedBackground = start(coordinator, marker: 3, priority: .background)
    for await state in observations where state.queued == 1 { break }
    let remainingBackground = start(coordinator, marker: 4, priority: .background)
    for await state in observations where state.queued == 2 { break }
    let firstInteractive = start(coordinator, marker: 3, priority: .interactive)
    for await state in observations where state.consumers == 5 { break }
    let secondInteractive = start(coordinator, marker: 3, priority: .interactive)
    for await state in observations where state.consumers == 6 { break }
    let laterInteractive = start(coordinator, marker: 5, priority: .interactive)
    for await state in observations where state.queued == 3 && state.consumers == 7 { break }
    firstInteractive.cancel()
    await #expect(throws: CancellationError.self) { try await firstInteractive.value }
    for await state in observations where state.consumers == 6 { break }
    await decoder.finish(1)
    #expect(await events.next() == 3)
    #expect(await decoder.markers[3] == 3)
    await decoder.finish(2)
    #expect(await events.next() == 4)
    #expect(await decoder.markers[4] == 5)
    await decoder.finish(3)
    #expect(await events.next() == 5)
    #expect(await decoder.markers[5] == 4)
    await decoder.finish(4)
    await decoder.finish(5)
    for task in [
      first, second, promotedBackground, remainingBackground, secondInteractive, laterInteractive,
    ] {
      _ = try await task.value
    }
    for await state in observations where state.running == 0 {
      #expect(state.queued == 0 && state.consumers == 0)
      break
    }
    #expect(await decoder.calls == 5)
    #expect(await decoder.maximumActive == 2)
  }

  @Test func cancellingQueuedWorkAllowsImmediateReenqueueWithoutStaleEntries() async throws {
    let decoder = DecodeGate()
    let coordinator = ImageDecodeCoordinator(decoder: decoder, limits: ImageLimits())
    var events = await decoder.started().makeAsyncIterator()
    let observations = await coordinator.observations()
    let first = start(coordinator, marker: 1)
    #expect(await events.next() == 1)
    let second = start(coordinator, marker: 2)
    #expect(await events.next() == 2)
    let third = start(coordinator, marker: 3)
    for await state in observations where state.queued == 1 { break }
    let cancelled = start(coordinator, marker: 4)
    for await state in observations where state.queued == 2 { break }
    let fifth = start(coordinator, marker: 5)
    for await state in observations where state.queued == 3 { break }
    cancelled.cancel()
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    for await state in observations where state.queued == 2 && state.consumers == 4 { break }
    let replacement = start(coordinator, marker: 4)
    for await state in observations where state.queued == 3 && state.consumers == 5 { break }
    await decoder.finish(1)
    #expect(await events.next() == 3)
    #expect(await decoder.markers[3] == 3)
    await decoder.finish(2)
    #expect(await events.next() == 4)
    #expect(await decoder.markers[4] == 5)
    await decoder.finish(3)
    #expect(await events.next() == 5)
    #expect(await decoder.markers[5] == 4)
    await decoder.finish(4)
    await decoder.finish(5)
    for task in [first, second, third, fifth, replacement] { _ = try await task.value }
    for await state in observations where state.running == 0 {
      #expect(state.queued == 0 && state.consumers == 0)
      break
    }
    #expect(await decoder.calls == 5)
    #expect(await decoder.maximumActive == 2)
  }

  @Test func scopedAndGlobalInvalidationKeepSurvivingOrderAndResetStatistics() async throws {
    let decoder = DecodeGate()
    let coordinator = ImageDecodeCoordinator(decoder: decoder, limits: ImageLimits())
    var events = await decoder.started().makeAsyncIterator()
    let observations = await coordinator.observations()
    let owner = AccountRef(id: AccountID(userID: "first"), sessionGeneration: 1)
    let other = AccountRef(id: AccountID(userID: "second"), sessionGeneration: 1)
    let first = start(coordinator, marker: 1, owner: owner)
    #expect(await events.next() == 1)
    let second = start(coordinator, marker: 2, owner: owner)
    #expect(await events.next() == 2)
    let otherBackground = start(coordinator, marker: 3, owner: other, priority: .background)
    for await state in observations where state.queued == 1 { break }
    let ownerInteractive = start(coordinator, marker: 4, owner: owner, priority: .interactive)
    for await state in observations where state.queued == 2 { break }
    let publicNormal = start(coordinator, marker: 5, priority: .normal)
    for await state in observations where state.queued == 3 { break }
    let ownerNormal = start(coordinator, marker: 6, owner: owner, priority: .normal)
    for await state in observations where state.queued == 4 { break }
    let otherInteractive = start(coordinator, marker: 7, owner: other, priority: .interactive)
    for await state in observations where state.queued == 5 && state.consumers == 7 { break }
    await coordinator.invalidate(scope: .account(owner.id))
    for task in [first, second, ownerInteractive, ownerNormal] {
      await #expect(throws: CancellationError.self) { try await task.value }
    }
    for await state in observations where state.queued == 3 && state.consumers == 3 {
      #expect(state.running == 2)
      break
    }
    await decoder.finish(1)
    #expect(await events.next() == 3)
    #expect(await decoder.markers[3] == 7)
    await decoder.finish(2)
    #expect(await events.next() == 4)
    #expect(await decoder.markers[4] == 5)
    await coordinator.invalidate(scope: nil)
    for task in [otherBackground, publicNormal, otherInteractive] {
      await #expect(throws: CancellationError.self) { try await task.value }
    }
    for await state in observations where state.queued == 0 && state.consumers == 0 {
      #expect(state.running == 2)
      break
    }
    await decoder.finish(3)
    await decoder.finish(4)
    for await state in observations where state.running == 0 {
      #expect(state.queued == 0 && state.consumers == 0)
      break
    }
    #expect(await decoder.calls == 4)
    #expect(await decoder.maximumActive == 2)
  }
}
