public enum NotificationFilterError: Error, Sendable, Equatable {
  case malformed, conflict, incomplete, unavailable, pending, staleIdentity, persistence, capacity
}

public enum MutedKeywordSurface: String, Sendable, Codable, CaseIterable {
  case notifications
  case homeTimeline = "home_timeline"
  case tweetReplies = "tweet_replies"
}

public enum MutedKeywordDuration: String, Sendable, Codable, CaseIterable {
  case forever = ""
  case day = "86400000"
  case week = "604800000"
  case month = "2592000000"
  public var milliseconds: Int64? { Int64(rawValue) }
}

public struct MutedKeyword: Sendable, Equatable, Codable, Identifiable {
  public let id: String
  public let keyword: String
  public let surfaces: [String]?
  public let options: [String]?
  public let createdAt: Int64?
  public let validFrom: Int64?
  public let validUntil: Int64?
  public let expiryKnown: Bool
  public let startKnown: Bool
  public let unresolvedFields: Set<String>?

  public init(
    id: String,
    keyword: String,
    surfaces: [String]?,
    options: [String]?,
    createdAt: Int64?,
    validFrom: Int64?,
    validUntil: Int64?,
    expiryKnown: Bool,
    startKnown: Bool,
    unresolvedFields: Set<String>?
  ) {
    self.id = id
    self.keyword = keyword
    self.surfaces = surfaces
    self.options = options
    self.createdAt = createdAt
    self.validFrom = validFrom
    self.validUntil = validUntil
    self.expiryKnown = expiryKnown
    self.startKnown = startKnown
    self.unresolvedFields = unresolvedFields
  }

  public var writable: Bool {
    guard !id.contains(","), unresolvedFields?.isEmpty != false, let surfaces, let options,
      createdAt != nil,
      expiryKnown, startKnown,
      !surfaces.isEmpty, Set(surfaces).count == surfaces.count,
      surfaces.allSatisfy({ MutedKeywordSurface(rawValue: $0) != nil }),
      Set(options).count == options.count,
      options.allSatisfy({ $0 == "exclude_following_accounts" })
    else { return false }
    return true
  }

  public func preservingKnown(from old: Self) -> Self {
    guard old.id == id, old.keyword == keyword else { return self }
    var missing = unresolvedFields ?? []
    if surfaces == nil { missing.insert("surfaces") }
    if options == nil { missing.insert("options") }
    if createdAt == nil { missing.insert("createdAt") }
    if !expiryKnown { missing.insert("validUntil") }
    if !startKnown { missing.insert("validFrom") }
    return Self(
      id: id, keyword: keyword, surfaces: surfaces ?? old.surfaces,
      options: options ?? old.options, createdAt: createdAt ?? old.createdAt,
      validFrom: startKnown ? validFrom : old.validFrom,
      validUntil: expiryKnown ? validUntil : old.validUntil,
      expiryKnown: expiryKnown, startKnown: startKnown,
      unresolvedFields: missing.isEmpty ? nil : missing)
  }
}

public enum AdvancedNotificationFilter: String, Sendable, Codable, CaseIterable {
  case notFollowing = "filter_not_following"
  case notFollowedBy = "filter_not_followed_by"
  case newUsers = "filter_new_users"
  case defaultProfileImage = "filter_default_profile_image"
  case noConfirmedEmail = "filter_no_confirmed_email"
  case noConfirmedPhone = "filter_no_confirmed_phone"
}

public struct AdvancedNotificationFilters: Sendable, Equatable, Codable {
  public let values: [String: Bool]
  public init(values: [String: Bool]) throws {
    guard Set(values.keys) == Set(AdvancedNotificationFilter.allCases.map(\.rawValue)) else {
      throw NotificationFilterError.incomplete
    }
    self.values = values
  }
  public static func form(_ field: AdvancedNotificationFilter, to value: Bool) -> [String: String] {
    [field.rawValue: value ? "true" : "false"]
  }
  public func changing(_ field: AdvancedNotificationFilter, to value: Bool) -> Self {
    var copy = self
    copy = Self(complete: values.merging([field.rawValue: value]) { _, new in new })
    return copy
  }
  private init(complete: [String: Bool]) { values = complete }
}

public struct CommunityNotificationSettings: Sendable, Equatable, Codable {
  public let pinnedTweet: Bool?
  /// Retained only for original-value verification. Never a displayed or writable setting.
  public let spaceStarted: String?
  public init(pinnedTweet: Bool?, spaceStarted: String?) {
    self.pinnedTweet = pinnedTweet
    self.spaceStarted = spaceStarted
  }
}

public struct JoinedCommunity: Sendable, Equatable, Codable, Identifiable {
  public let id: String
  public let name: String
  public init(id: String, name: String) {
    self.id = id
    self.name = name
  }
}
