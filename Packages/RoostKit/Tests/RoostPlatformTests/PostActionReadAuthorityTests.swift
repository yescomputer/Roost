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
  /// With or without an earlier read of the row, a later native read, with no second mutation,
  /// corrects the local ACK, and a row that does not state the field keeps that read's value.
  @Test(arguments: [false, true])
  func muteReadbackThenNewReadWins(readFirst: Bool) async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    await s.transport.configureMuteField(true)
    let source = LivePostActions(context: s.context)
    let model = PostActionsModel(muting: source, analytics: source, owner: s.base.owner)
    var post = row(s.base.owner, muted: readFirst ? false : nil)
    let verifier = LiveThreadPostVerifier(context: s.context)
    if readFirst {
      let before = try await verifier.detail(post.id!, owner: post.owner)
      post.conversationMuteReadVersion = before.conversationMuteObservation.map {
        .init(store: $0.clock, revision: $0.sequence)
      }
    }
    await model.changeMute(true, post: post)
    #expect(model.mutes[post.conversation!]?.result?.outcome == .confirmed(.ack))
    #expect(model.muteValue(post) == true)  // the earlier row cannot override new readback
    await s.transport.replaceMuteReading(false)
    let after = try await verifier.detail(post.id!, owner: post.owner)
    post.conversationMuted = after.conversationMuted
    post.conversationMuteReadVersion = after.conversationMuteObservation.map {
      .init(store: $0.clock, revision: $0.sequence)
    }
    await model.restoreMute(post)
    #expect(model.mutes[post.conversation!]?.value == false)
    #expect(model.muteValue(post) == false)
    post.conversationMuted = nil
    await model.restoreMute(post)
    #expect(model.mutes[post.conversation!]?.value == false)
    #expect(await s.transport.writes == 1)
  }
}
