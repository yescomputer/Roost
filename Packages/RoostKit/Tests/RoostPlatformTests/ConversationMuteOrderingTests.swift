import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostPersistence
import RoostProtocol
import RoostTestSupport
import Testing

@testable import RoostUI

@MainActor @Suite(.serialized) struct ConversationMuteOrderingTests {
  private func read(_ s: PostActionsTestSystem, owner: AccountRef? = nil) async throws
    -> PostRowModel
  {
    let owner = owner ?? s.base.owner
    let reader = TimelineReader(
      store: s.store, cache: try TimelineFileCache(root: s.base.root),
      source: LiveTimelineDataSource(context: s.context, catalog: ReviewedTimelineCatalog()))
    let binding = try await reader.open(
      slotID: UUID(),
      query: QueryIdentity(account: owner.id, timeline: .post, owner: "SYNTHETIC-post"),
      account: owner)
    _ = try await reader.load(.refresh, binding: binding)
    let rows = try await TimelineProjector().project(reader.snapshot(binding))
    return try #require(
      rows.flatMap(\.children).compactMap {
        if case .post(let row) = $0.content { return row }
        return nil
      }.first)
  }

  @Test(arguments: [false, true])
  func laterMuteACKReplacesEarlierRead(_ original: Bool) async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    await s.transport.configureMuteField(true)
    await s.transport.replaceMuteReading(original)
    let earlier = try await read(s)
    let source = LivePostActions(context: s.context)
    let model = PostActionsModel(muting: source, analytics: source, owner: s.base.owner)
    await model.restoreMute(earlier)
    await s.transport.configureMuteField(false)
    await model.changeMute(!original, post: earlier)
    #expect(model.muteValue(earlier) == !original)
    #expect(model.muteSource(earlier) == .ack)
    for null in [false, true] {
      await s.transport.configureMuteNull(null)
      let partial = try await read(s)
      await model.restoreMute(partial)
      #expect(partial.conversationMuteReadVersion == earlier.conversationMuteReadVersion)
      #expect(model.muteValue(partial) == !original)
      #expect(model.muteSource(partial) == .ack)
    }
    #expect(await s.transport.writes == 1)
  }

  @Test(arguments: [false, true])
  func laterReadWinsDelayedMuteReadback(_ original: Bool) async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    await s.transport.configureMuteField(true)
    await s.transport.replaceMuteReading(original)
    let earlier = try await read(s)
    let source = LivePostActions(context: s.context)
    let boundary = MuteDeliveryBoundary()
    let model = PostActionsModel(
      muting: DelayedMuteDelivery(source: source, boundary: boundary), analytics: source,
      owner: s.base.owner)
    await model.restoreMute(earlier)
    let job = Task { await model.changeMute(!original, post: earlier) }
    _ = try await boundary.entered.next()
    #expect(
      await source.muteState(earlier.conversation!, owner: earlier.owner)?.outcome
        == .confirmed(.ack))
    await s.transport.replaceMuteReading(original)
    let later = try await read(s)
    await model.restoreMute(later)
    boundary.release()
    await job.value
    #expect(model.muteValue(later) == original)
    #expect(model.muteSource(later) == .read)
    #expect(await s.transport.writes == 1)
  }

  @Test(arguments: [false, true])
  func laterReadWinsDelayedMuteACK(_ original: Bool) async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let earlier = try await read(s)
    let entered = TestEvents<Void>()
    let gate = TestSuspension()
    await s.transport.configureAfterWrite {
      entered.send(())
      try await gate.wait()
    }
    let source = LivePostActions(context: s.context)
    let model = PostActionsModel(muting: source, analytics: source, owner: s.base.owner)
    let job = Task { await model.changeMute(!original, post: earlier) }
    _ = try await entered.next()
    await s.transport.configureMuteField(true)
    await s.transport.replaceMuteReading(original)
    let later = try await read(s)
    await model.restoreMute(later)
    gate.release()
    await job.value
    #expect(model.muteValue(later) == original)
    #expect(model.muteSource(later) == .read)
    // The same read restored without the field keeps the read's value over the late ACK.
    var unstated = later
    unstated.conversationMuted = nil
    await model.restoreMute(unstated)
    #expect(model.mutes[unstated.conversation!]?.value == original)
    #expect(await s.transport.writes == 1)
  }

  @Test(arguments: [false, true])
  func earlierReadArrivingAfterMuteACKIsIgnored(_ original: Bool) async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let initial = try await read(s)
    let entered = TestEvents<Void>()
    let gate = TestSuspension()
    await s.transport.configureAfterRead { op, _ in
      guard op == "TweetDetail" else { return }
      entered.send(())
      try await gate.wait()
    }
    let pending = Task { try await read(s) }
    _ = try await entered.next()
    await s.transport.configureAfterRead { _, _ in }
    let source = LivePostActions(context: s.context)
    let model = PostActionsModel(muting: source, analytics: source, owner: s.base.owner)
    await model.changeMute(!original, post: initial)
    await s.transport.configureMuteField(true)
    await s.transport.replaceMuteReading(original)
    gate.release()
    let stale = try await pending.value
    await model.restoreMute(stale)
    #expect(model.muteValue(stale) == !original)
    #expect(model.muteSource(stale) == .ack)
    #expect(await s.transport.writes == 1)
  }

  @Test func cancelledMuteCannotEraseNewerRead() async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let initial = try await read(s)
    let entered = TestEvents<Void>()
    let gate = TestSuspension()
    await s.transport.configureAfterWrite {
      entered.send(())
      try await gate.wait()
    }
    let source = LivePostActions(context: s.context)
    let model = PostActionsModel(muting: source, analytics: source, owner: s.base.owner)
    let job = Task { await model.changeMute(true, post: initial) }
    _ = try await entered.next()
    await s.transport.configureMuteField(true)
    await s.transport.replaceMuteReading(false)
    let later = try await read(s)
    await model.restoreMute(later)
    job.cancel()
    gate.release()
    await job.value
    #expect(model.mutes[later.conversation!]?.value == false)
    #expect(model.mutes[later.conversation!]?.source == .read)
    #expect(model.mutes[later.conversation!]?.result?.outcome == .unknown)
  }

  @Test func newMuteSessionRestartsOrderAndRejectsPreviousACK() async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let initial = try await read(s)
    let source = LivePostActions(context: s.context)
    let boundary = MuteDeliveryBoundary()
    let model = PostActionsModel(
      muting: DelayedMuteDelivery(source: source, boundary: boundary), analytics: source,
      owner: s.base.owner)
    let job = Task { await model.changeMute(true, post: initial) }
    _ = try await boundary.entered.next()
    let owner = try await s.base.loginAgain()
    model.invalidate()
    let renewed = PostActionsModel(
      muting: DelayedMuteDelivery(source: source, boundary: boundary), analytics: source,
      owner: owner)
    await s.transport.configureMuteField(true)
    await s.transport.replaceMuteReading(false)
    // The read first reserves its consumer order (the first after `before`), then dispatches
    // its HTTP attempt. The row must carry the HTTP order; the consumer reservation is no
    // longer installation authority. The exact numbers are the clock's, not the contract.
    let before = try s.context.observations.begin(owner)
    let current = try await read(s, owner: owner)
    let after = try s.context.observations.begin(owner)
    let revision = try #require(current.conversationMuteReadVersion?.revision)
    #expect(revision > before.sequence + 1 && revision < after.sequence)
    await renewed.restoreMute(current)
    await renewed.restoreMute(initial)
    boundary.release()
    await job.value
    #expect(renewed.owner == owner && renewed.busy.isEmpty)
    #expect(renewed.mutes[current.conversation!]?.value == false)
    #expect(renewed.mutes[current.conversation!]?.source == .read)
    #expect(renewed.mutes[current.conversation!]?.result == nil)
    #expect(await s.transport.writes == 1)
  }
}

private final class MuteDeliveryBoundary: Sendable {
  let entered = TestEvents<Void>()
  let gate = TestSuspension()
  func wait() async throws {
    entered.send(())
    try await gate.wait()
  }
  func release() { gate.release() }
}

private struct DelayedMuteDelivery: ConversationMuting {
  let source: LivePostActions
  let boundary: MuteDeliveryBoundary
  func change(_ muted: Bool, post: PostIdentity, conversation: PostIdentity, owner: AccountRef)
    async -> PostActionResult<Bool>
  {
    let result = await source.change(muted, post: post, conversation: conversation, owner: owner)
    try? await boundary.wait()
    return result
  }
  func muteState(_ conversation: PostIdentity, owner: AccountRef) async -> PostActionResult<Bool>? {
    await source.muteState(conversation, owner: owner)
  }
}
