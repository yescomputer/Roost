public import RoostIdentity

public enum NotificationTab: String, Sendable, CaseIterable, Codable, Hashable {
  case all, mentions
  public var queryChild: String? { self == .all ? nil : "mentions" }
  public var viewedKey: PreferenceKey {
    self == .all ? .notificationViews : .notificationMentionViews
  }
  public init?(query: QueryIdentity) {
    guard case .notifications(_, let tab) = TimelineQuery(query) else { return nil }
    self = tab
  }
}
