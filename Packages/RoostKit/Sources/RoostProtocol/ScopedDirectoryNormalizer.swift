import Foundation
public import RoostDomain
public import RoostIdentity

/// Directories read for one requested subject: a list's followers or suggested people,
/// suggested lists, the lists related to a user, a community's media and post search, and the
/// account's Communities pages. X's answers do not echo the subject, so it comes only from the
/// request. Every entry must be of the kind the directory lists; cursors stay confined to the
/// exact query, and a directory whose record reviews no older page keeps none. A refresh
/// replaces the visible directory.
public enum ScopedDirectoryNormalizer {
  enum Item: Sendable { case user, list, post, community }

  struct Rule {
    let items: Set<Item>
    let paged: Bool
  }

  static func rule(for query: QueryIdentity) -> Rule? {
    guard let owner = query.owner, !owner.isEmpty, owner.utf8.count <= 1024,
      query.topic == nil, query.excludedTopicIDs.isEmpty
    else { return nil }
    let plain = query.filter.isEmpty && query.sort == "latest"
    let account = owner == query.account.userID
    switch query.timeline {
    case .listFollowers, .listSuggestions:
      return plain && query.child == nil ? Rule(items: [.user], paged: true) : nil
    case .listDiscovery:
      return plain && query.child == nil && account ? Rule(items: [.list], paged: false) : nil
    case .userLists:
      guard plain else { return nil }
      switch query.child {
      case "memberships": return Rule(items: [.list], paged: true)
      case "combined": return Rule(items: [.list], paged: false)
      // Only the signed-in account's own lists, asked about another user.
      case "ownerships": return !account ? Rule(items: [.list], paged: false) : nil
      default: return nil
      }
    case .communityMedia:
      return plain && query.child == nil ? Rule(items: [.post], paged: true) : nil
    case .communitySearch:
      let text = query.filter.trimmingCharacters(in: .whitespacesAndNewlines)
      return query.child == nil && ["top", "latest"].contains(query.sort) && !text.isEmpty
        && query.filter.utf8.count <= 512
        ? Rule(items: [.post], paged: false) : nil
    case .communitiesFeed:
      // Trending was observed carrying a module of suggested communities instead of posts.
      return query.child == nil && query.filter.isEmpty && account
        && ["recent", "trending"].contains(query.sort)
        ? Rule(items: [.post, .community], paged: true) : nil
    case .communitiesExplore:
      return plain && account && (query.child.map { !$0.isEmpty && $0.utf8.count <= 64 } ?? true)
        ? Rule(items: [.post], paged: true) : nil
    case .communityDiscovery:
      return plain && query.child == nil && account
        ? Rule(items: [.community], paged: false) : nil
    default: return nil
    }
  }

  /// Whether this query names one of these directories; requests are built only for those.
  public static func accepts(_ query: QueryIdentity) -> Bool { rule(for: query) != nil }

  /// The query parts that name one directory, length-prefixed so one value cannot imitate
  /// another's separators.
  public static func cursorContext(_ query: QueryIdentity) -> String {
    let ordered = query.filter.isEmpty && query.sort == "latest" ? [] : [query.sort, query.filter]
    return "directory:"
      + ([
        query.account.provider.rawValue, query.account.userID, query.timeline.rawValue,
        query.owner ?? "", query.child ?? "",
      ] + ordered)
      .map { String($0.utf8.count) + ":" + $0 }.joined()
  }

  public static func normalize(
    _ response: JSONValue, profile: NormalizationProfile, context: NormalizationContext
  ) async throws -> NormalizedBatch {
    guard let rule = rule(for: context.query),
      context.direction == .refresh || (rule.paged && context.direction == .append)
    else { throw NormalizationError.unexpectedIdentity }
    let batch = try await TimelineNormalizer.normalize(response, profile: profile, context: context)
    // A result of another kind is left out and the rest of the page stays; a page none of
    // whose results belongs here answers another request.
    var filter = DirectoryItemFilter { item in
      switch item {
      case .label: true
      case .user: rule.items.contains(.user)
      case .list: rule.items.contains(.list)
      case .post: rule.items.contains(.post)
      case .community: rule.items.contains(.community)
      default: false
      }
    }
    var instructions = filter.keep(batch.patch.instructions)
    guard !filter.rejectedEverything else { throw NormalizationError.unexpectedIdentity }
    let scope = cursorContext(context.query)
    let cursors: [CursorPosition: FieldInput<TimelineCursor>] =
      rule.paged
      ? batch.patch.cursors.mapValues { value in
        if case .value(let cursor) = value {
          return FieldInput.value(TimelineCursor(token: cursor.token, context: scope))
        }
        return value
      } : [:]
    if !rule.paged {
      // A single reviewed page: its own cursors must not offer an unreviewed request.
      instructions =
        instructions.filter {
          if case .terminate = $0 { return false }
          return true
        } + [.terminate(.append), .terminate(.prepend)]
    }
    return NormalizedBatch(
      entities: batch.entities,
      patch: TimelinePatch(
        query: batch.patch.query, direction: batch.patch.direction,
        instructions: (context.direction == .refresh ? [.clear] : []) + instructions,
        cursors: cursors), issues: batch.issues)
  }
}
