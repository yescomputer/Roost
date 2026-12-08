import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostUI

@MainActor struct ReadingZoomTransitionTests {
  private let owner = AccountRef(id: AccountID(userID: "zoom-reader"), sessionGeneration: 1)
  private let post = PostIdentity(postID: "shared-post")

  private func identity(
    scope: ReadingZoomScope, entry: String = "entry-one", child: String = "child-one"
  ) -> ReadingZoomIdentity {
    ReadingZoomIdentity(
      page: scope.id, owner: scope.owner,
      entry: EntryIdentity(
        query: QueryIdentity(account: scope.owner.id, timeline: .home), entryID: entry),
      child: child, post: post, content: .quote(post))
  }

  @Test func placementsAndPageLifetimesDoNotShareSourceIdentity() {
    let page = ReadingZoomScope(owner: owner)
    let first = identity(scope: page)
    #expect(first != identity(scope: page, entry: "entry-two"))
    #expect(first != identity(scope: page, child: "child-two"))
    #expect(first != identity(scope: ReadingZoomScope(owner: owner)))
    #expect(first == identity(scope: page))
  }

  @Test func sourceRequiresExactOwnerLivePageAndMotionPermission() {
    let page = ReadingZoomScope(owner: owner)
    let first = identity(scope: page)
    #expect(page.matches(first, owner: owner, reduceMotion: false))
    #expect(!page.matches(first, owner: owner, reduceMotion: true))
    #expect(
      !page.matches(
        first, owner: AccountRef(id: owner.id, sessionGeneration: 2), reduceMotion: false))
    #expect(
      !page.matches(
        first, owner: AccountRef(id: AccountID(userID: "another-reader"), sessionGeneration: 1),
        reduceMotion: false))
    #expect(!ReadingZoomScope(owner: owner).matches(first, owner: owner, reduceMotion: false))
    page.invalidate()
    #expect(!page.matches(first, owner: owner, reduceMotion: false))
  }

  @Test func repeatedRoutesKeepSeparateTokensAcrossPopAndExternalReplacement() throws {
    let registry = ReadingZoomNavigation()
    let a = AppRoute.post(post)
    let b = AppRoute.post(PostIdentity(postID: "another-post"))
    registry.append(a, source: nil, path: [], tab: .home)
    let oldA = try #require(registry.destinationToken(for: a, path: [a], tab: .home))
    registry.append(b, source: nil, path: [a], tab: .home)
    let middle = try #require(registry.destinationToken(for: b, path: [a, b], tab: .home))
    registry.append(a, source: nil, path: [a, b], tab: .home)
    let newA = try #require(registry.destinationToken(for: a, path: [a, b, a], tab: .home))
    #expect(oldA != newA)
    #expect(registry.source(for: oldA, route: a, tab: .home) == nil)
    #expect(registry.source(for: middle, route: b, tab: .home) == nil)
    #expect(registry.source(for: newA, route: a, tab: .home) == nil)
    #expect(registry.source(for: newA, route: a, tab: .bookmarks) == nil)
    registry.reconcile([a, b], tab: .home)
    #expect(registry.destinationToken(for: a, path: [a, b], tab: .home) == oldA)
    #expect(registry.destinationToken(for: b, path: [a, b], tab: .home) == middle)
    // A deep link arriving before the path observer runs cannot borrow old metadata.
    #expect(registry.destinationToken(for: a, path: [a, b, a], tab: .home) == nil)
    registry.reconcile([a, b, a], tab: .home)
    let externalA = try #require(registry.destinationToken(for: a, path: [a, b, a], tab: .home))
    #expect(externalA != newA)
    #expect(registry.source(for: externalA, route: a, tab: .home) == nil)
    registry.clear()
    #expect(registry.destinationToken(for: a, path: [a, b, a], tab: .home) == nil)
  }
}
