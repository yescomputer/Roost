import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

struct PostResultNoticeTests {
  private let account = AccountRef(id: AccountID(userID: "self-user"), sessionGeneration: 1)
  private let post = PostIdentity(postID: "post-1")

  @Test func autoDismissDelayCoversPostLinksVoiceOverAndExistingKinds() {
    for kind in [
      PostResultNotice.Kind.post, .reply, .quote, .thread,
    ] {
      let withPost = PostResultNotice(owner: account, tab: .home, kind: kind, post: post)
      #expect(
        withPost.autoDismissDelay(draftsVisible: false, voiceOverRunning: false) == .seconds(10))
      #expect(withPost.autoDismissDelay(draftsVisible: false, voiceOverRunning: true) == nil)
    }

    let withoutPost = PostResultNotice(owner: account, tab: .home, kind: .post, post: nil)
    #expect(
      withoutPost.autoDismissDelay(draftsVisible: false, voiceOverRunning: false) == .seconds(5))

    let deleted = PostResultNotice(owner: account, tab: .home, kind: .deleted)
    #expect(deleted.autoDismissDelay(draftsVisible: false, voiceOverRunning: false) == .seconds(5))
    #expect(deleted.autoDismissDelay(draftsVisible: false, voiceOverRunning: true) == nil)

    let failedCopy = PostResultNotice(owner: account, tab: .home, kind: .localCopyFailed)
    #expect(
      failedCopy.autoDismissDelay(draftsVisible: false, voiceOverRunning: false) == .seconds(5))

    let draftSaved = PostResultNotice(owner: account, tab: .home, kind: .draftSaved)
    #expect(draftSaved.autoDismissDelay(draftsVisible: false, voiceOverRunning: false) == nil)
    #expect(
      draftSaved.autoDismissDelay(draftsVisible: true, voiceOverRunning: false) == .seconds(5))
    #expect(draftSaved.autoDismissDelay(draftsVisible: true, voiceOverRunning: true) == nil)
  }

  @Test func navigationDismissesOnlyPostLinkedPublicationNotices() {
    let origin = PostResultNoticeLocation(tab: .home, path: [])
    let pushedPost = PostResultNoticeLocation(tab: .home, path: [.post(post)])
    let pushedOther = PostResultNoticeLocation(tab: .home, path: [.bookmarks])
    let switchedTab = PostResultNoticeLocation(tab: .search, path: [])

    let published = PostResultNotice(owner: account, tab: .home, kind: .post, post: post)
    #expect(!published.shouldDismissOnNavigation(from: origin, to: origin))
    #expect(published.shouldDismissOnNavigation(from: origin, to: pushedPost))
    #expect(published.shouldDismissOnNavigation(from: origin, to: pushedOther))
    #expect(published.shouldDismissOnNavigation(from: origin, to: switchedTab))

    // Popping a route also dismisses.
    #expect(published.shouldDismissOnNavigation(from: pushedOther, to: origin))

    // Non-post-linked and draft notices keep their existing rules.
    let draftSaved = PostResultNotice(owner: account, tab: .home, kind: .draftSaved)
    #expect(!draftSaved.shouldDismissOnNavigation(from: origin, to: pushedOther))
    let deleted = PostResultNotice(owner: account, tab: .home, kind: .deleted)
    #expect(!deleted.shouldDismissOnNavigation(from: origin, to: pushedOther))
  }

  @Test func aReplyUnderItsPostIsOnlyConfirmed() {
    let parent = PostIdentity(postID: "parent")
    func notice(_ target: DraftTarget, shown: AppRoute?) -> PostResultNotice {
      PostResultNotice(owner: account, tab: .home, target: target, post: post, shown: shown)
    }
    // The page of the answered post links to the reply itself.
    let under = notice(.reply(parent), shown: .post(parent))
    #expect(under.kind == .reply && under.post == nil)
    #expect(under.autoDismissDelay(draftsVisible: false, voiceOverRunning: false) == .seconds(5))
    #expect(notice(.reply(parent), shown: nil).post == post)
    #expect(notice(.reply(parent), shown: .post(post)).post == post)
    #expect(notice(.newPost, shown: .post(parent)).post == post)
  }

  @Test func aReissuedNoticeSaysTheSameAsANewOne() {
    let first = PostResultNotice(owner: account, tab: .home, kind: .post, post: post)
    let again = first.reissued()
    #expect(again.id != first.id)
    #expect(again.kind == first.kind && again.post == first.post && again.tab == first.tab)
  }
}
