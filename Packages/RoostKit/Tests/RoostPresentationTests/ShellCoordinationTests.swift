import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

@MainActor struct ShellCoordinationTests {
  private let owner = AccountRef(id: AccountID(userID: "100101"), sessionGeneration: 1)

  @Test func noticeHostEnforcesMutualExclusionWithNewestWinning() {
    let host = NoticeHost()
    let author = UserRowModel(
      id: UserIdentity(userID: "200202"), name: "Reader", username: "reader", avatar: nil,
      bio: "", followers: 1, following: 1, available: true)
    let post = PostRowModel(
      id: PostIdentity(postID: "p-1"), owner: owner, revision: 1, author: author,
      text: AttributedString("Hello"), createdAt: nil, counts: [:], media: [],
      quote: nil, repostedBy: nil, article: nil, available: true)
    let result = PostResultNotice(owner: owner, tab: .home, kind: .deleted)
    let deletion = ShellFailedDeletion(post: post, owner: owner, tab: .home)

    host.resultNotice = result
    #expect(host.resultNotice?.id == result.id)
    #expect(host.failedDeletion == nil)

    host.failedDeletion = deletion
    #expect(host.failedDeletion?.post.id == post.id)
    #expect(host.resultNotice == nil)

    host.resultNotice = result
    #expect(host.resultNotice?.id == result.id)
    #expect(host.failedDeletion == nil)

    host.clear()
    #expect(host.active == nil)
    #expect(!host.retryingDeletion)
  }

  @Test func shellRouterDerivesUncoveredStateFromAllModalConditions() {
    let router = ShellRouter()
    #expect(
      router.isUncovered(
        actionConfirmationPending: false,
        challengePending: false, browserActive: false))

    #expect(
      !router.isUncovered(
        actionConfirmationPending: true,
        challengePending: false, browserActive: false))
    #expect(
      !router.isUncovered(
        actionConfirmationPending: false,
        challengePending: true, browserActive: false))
    #expect(
      !router.isUncovered(
        actionConfirmationPending: false,
        challengePending: false, browserActive: true))

    router.managingAccounts = true
    #expect(router.hasModalPresentation)
    #expect(
      !router.isUncovered(
        actionConfirmationPending: false,
        challengePending: false, browserActive: false))

    router.managingAccounts = false
    router.managingTimelines = true
    #expect(router.hasModalPresentation)

    router.managingTimelines = false
    #expect(!router.hasModalPresentation)
    #expect(
      router.isUncovered(
        actionConfirmationPending: false,
        challengePending: false, browserActive: false))
  }
}
