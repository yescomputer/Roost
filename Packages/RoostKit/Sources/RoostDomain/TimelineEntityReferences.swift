public import RoostIdentity

/// Visible page dependencies stay pinned; recently closed or detached entities are bounded.
public struct TimelineEntityRetention: Sendable {
  public let unreferencedPosts: Int
  public let unreferencedUsers: Int
  public init(unreferencedPosts: Int = 2048, unreferencedUsers: Int = 512) {
    precondition(unreferencedPosts >= 0 && unreferencedUsers >= 0)
    self.unreferencedPosts = unreferencedPosts
    self.unreferencedUsers = unreferencedUsers
  }
}

/// The same reachable closure defines page snapshots, cache payloads and active retention.
/// Missing references stay in the set so a later read can fill an unavailable row.
struct TimelineEntityReferences: Equatable {
  var posts: Set<PostIdentity> = []
  var users: Set<UserIdentity> = []

  init(entries: [TimelineEntry], post: (PostIdentity) -> PostRecord?) {
    func collect(_ item: TimelineItemContent) {
      switch item {
      case .post(let reference, let repost):
        if let id = reference.identity { posts.insert(id) }
        if let repost {
          posts.insert(repost.outerPost)
          if let id = repost.original.identity { posts.insert(id) }
          if let actor = repost.actor { users.insert(actor) }
        }
      case .user(let user): users.insert(user)
      case .notification(let notification):
        posts.formUnion(notification.targets.compactMap(\.identity))
        users.formUnion(notification.actors ?? [])
      default: break
      }
    }
    for entry in entries {
      switch entry.content {
      case .item(let item): collect(item)
      case .module(let children):
        for child in children { collect(child.content) }
      }
    }
    var pending = Array(posts)
    while let id = pending.popLast() {
      guard let record = post(id) else { continue }
      if let author = record.author { users.insert(author) }
      if let replyAuthor = record.replyAuthor { users.insert(replyAuthor) }
      for reference in [record.quote, record.repost] {
        if let id = reference?.identity, posts.insert(id).inserted { pending.append(id) }
      }
    }
  }
}
