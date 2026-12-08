import RoostIdentity

extension Media {
  public func replacingDownloadPermission(_ permission: Bool?, complete: Bool? = nil) -> Media {
    Media(
      id: id, kind: kind, previewURL: previewURL, alt: alt, width: width, height: height,
      durationMilliseconds: durationMilliseconds, variants: variants, taggedUsers: taggedUsers,
      sourceVideo: sourceVideo, allowDownload: permission,
      downloadPermissionIsComplete: complete ?? downloadPermissionIsComplete)
  }
}

extension EntityDelta {
  /// Union only this response. A later complete detail can explicitly replace a prohibition;
  /// neither occurrence order nor an omitted field within this response can erase one.
  public func restrictiveUnion() -> EntityDelta {
    var sensitive: Set<PostIdentity> = []
    var prohibited: [PostIdentity: Set<MediaIdentity>] = [:]
    var muted: Set<PostIdentity> = []
    var visibility: [PostIdentity: PostVisibility] = [:]
    for post in posts {
      if post.possiblySensitive == .value(true) { sensitive.insert(post.id) }
      if case .value(let media) = post.media {
        for item in media where item.allowDownload == false {
          prohibited[post.id, default: []].insert(item.id)
        }
      }
    }
    for viewer in postViewers where viewer.conversationMuted == .value(true) {
      muted.insert(viewer.post)
    }
    // A tombstone/unavailable occurrence can precede a complete copy of the same post.
    // Preserve that response's strongest visibility on every occurrence, as for media.
    for viewer in postViewers {
      guard case .value(let value) = viewer.visibility else { continue }
      if let previous = visibility[viewer.post] {
        visibility[viewer.post] = Self.restrictiveVisibility(previous, value)
      } else {
        visibility[viewer.post] = value
      }
    }
    var result = self
    for index in result.posts.indices {
      let id = result.posts[index].id
      if sensitive.contains(id) { result.posts[index].possiblySensitive = .value(true) }
      if case .value(let media) = result.posts[index].media {
        result.posts[index].media = .value(
          media.map { item in
            prohibited[id]?.contains(item.id) == true
              ? item.replacingDownloadPermission(false) : item
          })
      }
    }
    for index in result.postViewers.indices {
      let id = result.postViewers[index].post
      if muted.contains(id) { result.postViewers[index].conversationMuted = .value(true) }
      if let value = visibility[id] { result.postViewers[index].visibility = .value(value) }
    }
    return result
  }

  private static func restrictiveVisibility(_ first: PostVisibility, _ second: PostVisibility)
    -> PostVisibility
  {
    func rank(_ value: PostVisibility) -> Int {
      switch value {
      case .visible: 0
      case .historicalVersion: 1
      case .limited: 2
      case .unavailable: 3
      }
    }
    if rank(first) != rank(second) { return rank(first) > rank(second) ? first : second }
    switch (first, second) {
    case (.limited(let a), .limited(let b)):
      return .limited([a, b].compactMap { $0 }.sorted().first)
    case (.unavailable(let a), .unavailable(let b)):
      return .unavailable([a, b].compactMap { $0 }.sorted().first)
    default: return first
    }
  }
}
