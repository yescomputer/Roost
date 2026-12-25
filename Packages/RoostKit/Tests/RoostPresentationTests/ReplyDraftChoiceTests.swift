import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

struct ReplyDraftChoiceTests {
  @Test func onlyIndependentCurrentOwnerRepliesInReviewOrder() {
    let owner = AccountRef(id: AccountID(userID: "one"), sessionGeneration: 1)
    let parent = PostIdentity(postID: "parent")
    let target = DraftTarget.reply(parent)
    let pending = Draft(owner: owner.id, target: target, text: "pending")
    let newer = Draft(owner: owner.id, target: target, text: "new")
    let done = Draft(owner: owner.id, target: target, text: "done")
    let batch = DraftBatch(
      drafts: [
        newer, pending, done, Draft(owner: owner.id, target: .quote(parent), text: "quote"),
        Draft(owner: owner.id, target: .reply(PostIdentity(postID: "other")), text: "other"),
        Draft(owner: AccountID(userID: "two"), target: target, text: "other owner"),
        Draft(owner: owner.id, target: target, text: "part", threadID: UUID()),
      ], unreadable: [],
      publicationSnapshot: .init(
        storeID: ObjectIdentifier(NSObject()), owner: owner,
        receiptDraftIDs: [pending.id, done.id], confirmedReplyIDs: [done.id]))
    #expect(batch.replyChoices(owner: owner, target: target) == [pending, newer])
    #expect(batch.replyChoices(owner: owner, target: .quote(parent)).isEmpty)
  }
}
