import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

@MainActor struct ActionConfirmationTests {
  let owner = AccountRef(id: AccountID(userID: "confirmation-a"), sessionGeneration: 1)
  @Test func cancellationAndRepeatedConfirmationNeverDuplicateAnAction() throws {
    let model = ActionConfirmation(owner: owner)
    model.setActive(true)
    var writes = 0
    model.request(owner: owner, title: "Like", message: "target", required: true) { writes += 1 }
    let cancelled = try #require(model.pending?.id)
    #expect(writes == 0)
    model.cancel()
    model.confirm(cancelled)
    #expect(writes == 0)
    model.request(owner: owner, title: "Like", message: "target", required: true) { writes += 1 }
    let accepted = try #require(model.pending?.id)
    model.confirm(accepted)
    model.confirm(accepted)
    #expect(writes == 1 && model.pending == nil)
  }
  @Test func leavingSceneOrChangingSessionInvalidatesTheCapturedIntent() throws {
    let model = ActionConfirmation(owner: owner)
    model.setActive(true)
    var writes = 0
    model.request(owner: owner, title: "Follow", message: "target", required: true) { writes += 1 }
    let id = try #require(model.pending?.id)
    model.setActive(false)
    model.confirm(id)
    model.request(owner: owner, title: "Follow", message: "target", required: false) { writes += 1 }
    #expect(writes == 0)
    let replaced = ActionConfirmation(owner: AccountRef(id: owner.id, sessionGeneration: 2))
    replaced.setActive(true)
    replaced.request(owner: owner, title: "Follow", message: "target", required: false) {
      writes += 1
    }
    #expect(writes == 0)
  }
  @Test func disabledConfirmationKeepsTheImmediatePath() {
    let model = ActionConfirmation(owner: owner)
    model.setActive(true)
    var writes = 0
    model.request(owner: owner, title: "Post", message: "draft", required: false) { writes += 1 }
    #expect(writes == 1 && model.pending == nil)
    for key in [PreferenceKey.confirmLike, .confirmFollow, .confirmPost] {
      #expect(key.defaultValue == "off" && key.isDevice && key.accepts("on"))
      #expect(PreferenceGroup.portableKeys.contains(key))
    }
  }
}
