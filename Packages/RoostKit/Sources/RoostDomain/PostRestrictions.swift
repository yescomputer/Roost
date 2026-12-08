public import RoostIdentity

/// An appearance is not the post body: a repost event and its placement remain independent
/// even when several appearances share one original. Context survives a sheet or export.
public struct PostAppearance: Sendable, Equatable, Hashable {
  public enum Context: String, Sendable, Hashable {
    case entity, timeline, detail, history, quote, notification
  }
  public let post: PostIdentity
  public let original: PostIdentity?
  public let occurrence: OccurrenceIdentity?
  public let context: Context
  public let ancestors: [PostIdentity]
  public let unavailable: Bool
  public var postID: String { post.postID }
  public init(
    post: PostIdentity, original: PostIdentity? = nil, occurrence: OccurrenceIdentity? = nil,
    context: Context = .entity, ancestors: [PostIdentity] = [], unavailable: Bool = false
  ) {
    self.post = post
    self.original = original
    self.occurrence = occurrence
    self.context = context
    self.ancestors = ancestors
    self.unavailable = unavailable
  }
}

/// The sole restriction calculation for a normalized appearance. It does not mutate the
/// original entity or grant another appearance the local view's reveal permission.
public struct EffectivePostRestrictions: Sendable, Equatable {
  private struct Fields: Sendable, Equatable {
    let appearance: PostAppearance
    let content: PostProjection?
    let chain: [PostProjection]
    let available: Bool
    let warning: PostMediaWarning?
    let possiblySensitive: Bool?
    let downloads: [MediaIdentity: MediaAccess.DownloadPermission]
  }
  private final class Box: Sendable, Equatable {
    let fields: Fields
    init(_ fields: Fields) { self.fields = fields }
    static func == (lhs: Box, rhs: Box) -> Bool {
      lhs === rhs || lhs.fields == rhs.fields
    }
  }
  private let box: Box
  public var appearance: PostAppearance { box.fields.appearance }
  public var content: PostProjection? { box.fields.content }
  public var chain: [PostProjection] { box.fields.chain }
  public var available: Bool { box.fields.available }
  public var warning: PostMediaWarning? { box.fields.warning }
  public var possiblySensitive: Bool? { box.fields.possiblySensitive }
  public var downloads: [MediaIdentity: MediaAccess.DownloadPermission] { box.fields.downloads }

  public init(
    appearance: PostAppearance, content: PostProjection?, chain: [PostProjection],
    available: Bool, warning: PostMediaWarning?, possiblySensitive: Bool?,
    downloads: [MediaIdentity: MediaAccess.DownloadPermission]
  ) {
    box = Box(
      Fields(
        appearance: appearance, content: content, chain: chain, available: available,
        warning: warning, possiblySensitive: possiblySensitive, downloads: downloads))
  }

  public var unknownVisibility: [PostIdentity] {
    var seen: Set<PostIdentity> = []
    return chain.compactMap {
      $0.viewer.visibility == nil && seen.insert($0.post.id).inserted ? $0.post.id : nil
    }
  }
  public func mediaAccess(settings: SensitiveMediaSettings? = nil, revealed: Bool = false)
    -> MediaAccess
  {
    MediaAccess(
      warning: warning, isRevealed: revealed,
      available: available && content?.post.author != nil && content?.post.content != nil,
      possiblySensitive: possiblySensitive, settings: settings, downloads: downloads,
      requiresMembership: true)
  }
}

public enum PostRestrictionUse: Sendable { case reading, download, export }

public nonisolated func effectiveRestrictions(
  appearance: PostAppearance, projection: (PostIdentity) -> PostProjection?,
  position: (OccurrenceIdentity) -> TimelineItemContent? = { _ in nil },
  use: PostRestrictionUse = .reading
) -> EffectivePostRestrictions {
  var chain: [PostProjection] = []
  var available = !appearance.unavailable
  var warning: PostMediaWarning?
  var sensitive: Bool?
  var downloads: [MediaIdentity: MediaAccess.DownloadPermission] = [:]
  var terminal: PostProjection?
  if let occurrence = appearance.occurrence {
    switch (appearance.context, position(occurrence)) {
    case (.notification, .notification(let notification)):
      available =
        available
        && notification.targets.contains {
          if case .present(let id) = $0 { id == appearance.post } else { false }
        }
    case (_, .post(let reference, let repost)):
      if case .present = reference {} else { available = false }
      available =
        available
        && (repost?.outerPost ?? reference.identity)
          == (appearance.ancestors.first ?? appearance.post)
    default: available = false
    }
  }
  // Each branch owns its cycle guard; an ancestor may legitimately share the target's body.
  for root in appearance.ancestors + [appearance.post] {
    var next: PostIdentity? = root
    var visited: Set<PostIdentity> = []
    while let id = next {
      guard visited.count < 32, visited.insert(id).inserted, let value = projection(id) else {
        available = false
        break
      }
      chain.append(value)
      // Reading can show an assembled partial body. Executing an export requires an
      // explicit visibility decision for every entity along this appearance's chain.
      if value.viewer.visibility == nil, use != .reading { available = false }
      if let visibility = value.viewer.visibility, visibility != .visible {
        if visibility != .historicalVersion
          || (appearance.context != .history
            && appearance.occurrence?.entry.query.timeline != .editHistory)
          || use == .export || (use == .download && id == appearance.post)
        {
          available = false
        }
      }
      if let current = value.post.mediaWarning {
        // Deterministic selection of the displayed label; the presence of any warning masks.
        let old = (warning?.title ?? "") + (warning?.text ?? "")
        if warning == nil || (current.title ?? "") + (current.text ?? "") < old {
          warning = current
        }
      }
      if value.post.possiblySensitive == true {
        sensitive = true
      } else if sensitive == nil {
        sensitive = value.post.possiblySensitive
      }
      for media in (value.post.media ?? []) + (value.post.articlePreview?.body?.media ?? []) {
        let permission: MediaAccess.DownloadPermission =
          switch media.allowDownload {
          case true?: .allowed
          case false?: .denied
          case nil: .unknown
          }
        if downloads[media.id] == .denied || permission == .denied {
          downloads[media.id] = .denied
        } else if downloads[media.id] == nil || permission == .allowed {
          downloads[media.id] = permission
        }
      }
      if let repost = value.post.repost {
        guard case .present(let original) = repost else {
          available = false
          break
        }
        next = original
      } else {
        if appearance.context == .quote, root == appearance.ancestors.last {
          if case .present(let id)? = value.post.quote, id == appearance.post {
          } else {
            available = false
          }
        }
        if root == appearance.post { terminal = value }
        next = nil
      }
    }
  }
  if let expected = appearance.original, terminal?.post.id != expected { available = false }
  let members = Set(
    ((terminal?.post.media ?? []) + (terminal?.post.articlePreview?.body?.media ?? [])).map(\.id))
  downloads = downloads.filter { members.contains($0.key) }
  let resolved = PostAppearance(
    post: appearance.post, original: terminal?.post.id, occurrence: appearance.occurrence,
    context: appearance.context, ancestors: appearance.ancestors,
    unavailable: appearance.unavailable)
  return EffectivePostRestrictions(
    appearance: resolved, content: terminal, chain: chain, available: available,
    warning: warning, possiblySensitive: sensitive, downloads: downloads)
}

extension TimelineSnapshot {
  public func effectiveRestrictions(
    appearance: PostAppearance, positions: TimelineAppearanceIndex? = nil
  ) -> EffectivePostRestrictions {
    let positions = positions ?? TimelineAppearanceIndex(entries: state.entries)
    return RoostDomain.effectiveRestrictions(
      appearance: appearance, projection: { posts[$0] },
      position: { positions.item(at: $0) })
  }
}

/// One lookup scans for the first placement instead of indexing every entry, with the same
/// answer as `TimelineAppearanceIndex`: duplicate IDs resolve to their first placement.
nonisolated func appearanceItem(_ occurrence: OccurrenceIdentity, entries: [TimelineEntry])
  -> TimelineItemContent?
{
  guard let entry = entries.first(where: { $0.id == occurrence.entry }) else { return nil }
  switch entry.content {
  case .item(let value): return occurrence.childID == nil ? value : nil
  case .module(let children):
    guard let childID = occurrence.childID else { return nil }
    return children.first { $0.id == childID }?.content
  }
}
