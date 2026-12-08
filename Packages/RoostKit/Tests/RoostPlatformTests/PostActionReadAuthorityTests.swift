import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostProtocol
import RoostTestSupport
import Testing

@testable import RoostUI

@MainActor @Suite(.serialized) struct PostActionReadAuthorityTests {
  private func row(_ owner: AccountRef, muted: Bool? = nil) -> PostRowModel {
    var row = PostRowModel(
      id: .init(postID: "SYNTHETIC-post"), owner: owner,
      revision: 1, author: nil, text: nil, createdAt: nil, counts: [:], media: [],
      quote: nil, repostedBy: nil, article: nil, available: true)
    row.conversation = .init(postID: "SYNTHETIC-conversation")
    row.conversationMuted = muted
    return row
  }
  @Test func freshMuteReadWinsACK() async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let source = LivePostActions(context: s.context)
    let model = PostActionsModel(muting: source, analytics: source, owner: s.base.owner)
    var post = row(s.base.owner)
    await model.changeMute(true, post: post)
    #expect(model.mutes[post.conversation!]?.value == true)
    #expect(model.mutes[post.conversation!]?.result?.outcome == .confirmed(.ack))
    // A separate new native read, with no second mutation, corrects the old local ACK.
    await s.transport.configureMuteField(true)
    await s.transport.replaceMuteReading(false)
    let detail = try await LiveThreadPostVerifier(context: s.context).detail(
      post.id!, owner: post.owner)
    post.conversationMuted = detail.conversationMuted
    post.conversationMuteReadVersion = detail.conversationMuteObservation.map {
      .init(store: $0.clock, revision: $0.sequence)
    }
    await model.restoreMute(post)
    #expect(model.mutes[post.conversation!]?.value == false)
    post.conversationMuted = nil
    await model.restoreMute(post)
    #expect(model.mutes[post.conversation!]?.value == false)
    #expect(await s.transport.writes == 1)
  }
  @Test func muteReadbackThenNewReadWins() async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    await s.transport.configureMuteField(true)
    let source = LivePostActions(context: s.context)
    let model = PostActionsModel(muting: source, analytics: source, owner: s.base.owner)
    var post = row(s.base.owner, muted: false)
    let verifier = LiveThreadPostVerifier(context: s.context)
    let before = try await verifier.detail(post.id!, owner: post.owner)
    post.conversationMuteReadVersion = before.conversationMuteObservation.map {
      .init(store: $0.clock, revision: $0.sequence)
    }
    await model.changeMute(true, post: post)
    #expect(model.mutes[post.conversation!]?.result?.outcome == .confirmed(.ack))
    #expect(model.muteValue(post) == true)  // the earlier row cannot override new readback
    await s.transport.replaceMuteReading(false)
    let after = try await verifier.detail(post.id!, owner: post.owner)
    post.conversationMuteReadVersion = after.conversationMuteObservation.map {
      .init(store: $0.clock, revision: $0.sequence)
    }
    await model.restoreMute(post)
    #expect(model.mutes[post.conversation!]?.value == false)
    #expect(model.muteValue(post) == false)
  }
  @Test func lateMuteACKCannotReplaceRead() async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let entered = TestEvents<Void>()
    let gate = TestSuspension()
    await s.transport.configureAfterWrite {
      entered.send(())
      try await gate.wait()
    }
    let source = LivePostActions(context: s.context)
    let model = PostActionsModel(muting: source, analytics: source, owner: s.base.owner)
    let original = row(s.base.owner)
    let job = Task { await model.changeMute(true, post: original) }
    _ = try await entered.next()
    await s.transport.configureMuteField(true)
    await s.transport.replaceMuteReading(false)
    let detail = try await LiveThreadPostVerifier(context: s.context).detail(
      original.id!, owner: original.owner)
    var current = original
    current.conversationMuted = detail.conversationMuted
    current.conversationMuteReadVersion = detail.conversationMuteObservation.map {
      .init(store: $0.clock, revision: $0.sequence)
    }
    await model.restoreMute(current)
    gate.release()
    await job.value
    #expect(model.mutes[current.conversation!]?.value == false)
    current.conversationMuted = nil
    await model.restoreMute(current)
    #expect(model.mutes[current.conversation!]?.value == false)
    #expect(await s.transport.writes == 1)
  }

}
