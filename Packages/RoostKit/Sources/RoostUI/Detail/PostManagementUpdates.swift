public import Observation
import RoostDomain
package import RoostIdentity
import SwiftUI

@MainActor @Observable public final class PostManagementUpdates {
  private var owners: Set<AccountRef> = []
  private var posts: [AccountRef: [PostIdentity: UInt64]] = [:]
  private var profiles: [AccountRef: UInt64] = [:]
  private var replies: [AccountRef: [PostIdentity: PostIdentity]] = [:]
  public init() {}
  func confirm(_ post: PostIdentity, owner: AccountRef, profileChanged: Bool) {
    guard owners.contains(owner) else { return }
    posts[owner, default: [:]][post, default: 0] &+= 1
    if profileChanged { profiles[owner, default: 0] &+= 1 }
  }
  func published(_ post: PostIdentity, target: DraftTarget, owner: AccountRef) {
    guard owners.contains(owner) else { return }
    switch target {
    case .reply(let parent):
      replies[owner, default: [:]][parent] = post
      confirm(parent, owner: owner, profileChanged: true)
    case .quote(let parent): confirm(parent, owner: owner, profileChanged: true)
    case .newPost, .community: profiles[owner, default: 0] &+= 1
    }
  }
  func deleted(
    _ post: PostIdentity, replyTo: PostIdentity?, quote: PostIdentity?, owner: AccountRef
  ) {
    guard owners.contains(owner) else { return }
    replies[owner] = replies[owner]?.filter { $0.value != post && $0.key != post }
    for id in Set([post, replyTo, quote].compactMap { $0 }) {
      confirm(id, owner: owner, profileChanged: false)
    }
    profiles[owner, default: 0] &+= 1
  }
  func publishedReply(
    for query: QueryIdentity, owner: AccountRef, isVisible: (PostIdentity) -> Bool
  ) -> PostIdentity? {
    guard query.account == owner.id, query.timeline == .post, let id = query.owner,
      let reply = replies[owner]?[PostIdentity(postID: id)], !isVisible(reply)
    else { return nil }
    return reply
  }
  func publishedReply(for query: QueryIdentity, owner: AccountRef, visible: Set<PostIdentity>)
    -> PostIdentity?
  {
    publishedReply(for: query, owner: owner) { visible.contains($0) }
  }
  func version(_ query: QueryIdentity, owner: AccountRef) -> UInt64 {
    guard query.account == owner.id else { return 0 }
    if query.timeline == .user {
      return query.owner == owner.id.userID ? profiles[owner] ?? 0 : 0
    }
    if query.timeline == .userName { return profiles[owner] ?? 0 }
    guard [TimelineKind.post, .hiddenReplies].contains(query.timeline), let id = query.owner else {
      return 0
    }
    return posts[owner]?[PostIdentity(postID: id)] ?? 0
  }
  package func retain(_ owners: Set<AccountRef>) {
    self.owners = owners
    posts = posts.filter { owners.contains($0.key) }
    profiles = profiles.filter { owners.contains($0.key) }
    replies = replies.filter { owners.contains($0.key) }
  }
}

/// A retained navigation page can miss observation callbacks while covered. Compare its
/// last consumed revision again on return, without borrowing another page or session's state.
struct PostManagementPageRevision {
  private var query: QueryIdentity?
  private var owner: AccountRef?
  private var version: UInt64?

  mutating func changed(query: QueryIdentity, owner: AccountRef, version: UInt64) -> Bool {
    let changed = self.query == query && self.owner == owner && self.version != version
    self.query = query
    self.owner = owner
    self.version = version
    return changed
  }
}
