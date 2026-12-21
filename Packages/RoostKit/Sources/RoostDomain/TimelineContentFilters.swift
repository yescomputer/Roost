import Foundation
public import RoostIdentity

public enum TimelinePostType: String, CaseIterable, Codable, Sendable {
  case reposts, replies, quotes, media
}

/// Local display choices, stored in the existing account preference row. They do not form
/// a server query, change its cursor or remove cached entities.
public struct TimelineContentFilters: Sendable, Equatable {
  private struct Scope: Codable, Hashable, Sendable {
    let timeline: TimelineKind
    let owner: String?
    let child: String?
    let sort: String
    let filter: String
    let topic: String?
    init(_ query: QueryIdentity) {
      timeline = query.timeline
      owner = query.owner
      child = query.child
      // The post types hidden on Following apply in both of its orders.
      sort = query.isFollowingPopular ? FollowingTimelineOrder.latest.rawValue : query.sort
      filter = query.filter
      topic = query.topic
    }
    var valid: Bool {
      TimelineContentFilters.supported.contains(timeline)
        && [owner, child, sort, filter, topic].compactMap(\.self).allSatisfy {
          $0.utf8.count <= 4096
        }
    }
  }
  private struct Record: Codable, Sendable, Equatable {
    let scope: Scope
    let hidden: [TimelinePostType]
  }
  private struct File: Codable {
    let version: Int
    let timelines: [Record]
  }
  private let records: [Record]
  public let storedValue: String
  private static let supported: Set<TimelineKind> = [
    .home, .bookmarks, .likes, .list, .community, .topic, .custom, .search, .user, .userName,
    .userPosts,
  ]
  /// Post-type filters apply to post results only; People and Lists searches return accounts
  /// and lists. Stored choices for those scopes stay readable but no longer apply.
  public static func supports(_ query: QueryIdentity) -> Bool {
    if case .search(_, _, let child) = TimelineQuery(query), child == .user || child == .list {
      return false
    }
    return Scope(query).valid
  }
  public static func availableTypes(in query: QueryIdentity) -> Set<TimelinePostType> {
    guard supports(query) else { return [] }
    var types = Set(TimelinePostType.allCases)
    if case .search(_, _, let child) = TimelineQuery(query), child == .image || child == .video {
      types.remove(.media)
    }
    return types
  }
  public init() {
    records = []
    storedValue = "{\"timelines\":[],\"version\":1}"
  }
  private init?(_ records: [Record]) {
    guard records.count <= 128, Set(records.map(\.scope)).count == records.count,
      records.allSatisfy({
        $0.scope.valid && !$0.hidden.isEmpty && Set($0.hidden).count == $0.hidden.count
      })
    else { return nil }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    guard let data = try? encoder.encode(File(version: 1, timelines: records)),
      data.count <= 1_048_576, let value = String(data: data, encoding: .utf8)
    else { return nil }
    self.records = records
    storedValue = value
  }
  public init?(storedValue: String) {
    guard storedValue.utf8.count <= 1_048_576,
      let file = try? JSONDecoder().decode(File.self, from: Data(storedValue.utf8)),
      file.version == 1
    else { return nil }
    self.init(file.timelines)
  }
  public func hidden(in query: QueryIdentity) -> Set<TimelinePostType> {
    Set(records.first { $0.scope == Scope(query) }?.hidden ?? [])
      .intersection(Self.availableTypes(in: query))
  }
  public func setting(_ hidden: Set<TimelinePostType>, for query: QueryIdentity) -> Self? {
    let scope = Scope(query)
    guard scope.valid, hidden.isSubset(of: Self.availableTypes(in: query)) else { return nil }
    var next = records.filter { $0.scope != scope }
    if !hidden.isEmpty {
      next.append(Record(scope: scope, hidden: TimelinePostType.allCases.filter(hidden.contains)))
    }
    return Self(next)
  }
}
