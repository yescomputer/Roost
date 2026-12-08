public import Foundation
public import RoostIdentity

/// Values reported by X. Missing values carry no inference about location or verification.
public struct AccountAbout: Sendable, Equatable {
  public let user: UserIdentity
  public let username: String
  public var createdAt: Date?
  public var basedIn: String?
  public var countryAccurate: Bool?
  public var locationAccurate: Bool?
  public var source: String?
  public var usernameChanges: Int?
  public var usernameChangedAt: Date?
  public var blueVerified: Bool?
  public var verified: Bool?
  public var identityVerified: Bool?
  public var verifiedSince: Date?
  public var affiliate: String?
  public var learnMore: URL?

  public init(
    user: UserIdentity,
    username: String,
    createdAt: Date? = nil,
    basedIn: String? = nil,
    countryAccurate: Bool? = nil,
    locationAccurate: Bool? = nil,
    source: String? = nil,
    usernameChanges: Int? = nil,
    usernameChangedAt: Date? = nil,
    blueVerified: Bool? = nil,
    verified: Bool? = nil,
    identityVerified: Bool? = nil,
    verifiedSince: Date? = nil,
    affiliate: String? = nil,
    learnMore: URL? = nil
  ) {
    self.user = user
    self.username = username
    self.createdAt = createdAt
    self.basedIn = basedIn
    self.countryAccurate = countryAccurate
    self.locationAccurate = locationAccurate
    self.source = source
    self.usernameChanges = usernameChanges
    self.usernameChangedAt = usernameChangedAt
    self.blueVerified = blueVerified
    self.verified = verified
    self.identityVerified = identityVerified
    self.verifiedSince = verifiedSince
    self.affiliate = affiliate
    self.learnMore = learnMore
  }

  public var hasDisplayDetails: Bool {
    createdAt != nil || basedIn != nil || source != nil || usernameChanges != nil
      || usernameChangedAt != nil || blueVerified != nil || verified != nil
      || identityVerified != nil || verifiedSince != nil || affiliate != nil || learnMore != nil
  }

  public static func safeLink(_ text: String?) -> URL? {
    guard let text, let url = URL(string: text), url.scheme?.lowercased() == "https",
      url.host?.isEmpty == false, url.user == nil, url.password == nil,
      url.port == nil || url.port == 443
    else { return nil }
    return url
  }

  public func preservingKnown(_ old: Self?) -> Self {
    guard let old, old.user == user, old.username.caseInsensitiveCompare(username) == .orderedSame
    else { return self }
    var value = self
    value.createdAt = createdAt ?? old.createdAt
    value.basedIn = basedIn ?? old.basedIn
    value.countryAccurate = countryAccurate ?? old.countryAccurate
    value.locationAccurate = locationAccurate ?? old.locationAccurate
    value.source = source ?? old.source
    value.usernameChanges = usernameChanges ?? old.usernameChanges
    value.usernameChangedAt = usernameChangedAt ?? old.usernameChangedAt
    value.blueVerified = blueVerified ?? old.blueVerified
    value.verified = verified ?? old.verified
    value.identityVerified = identityVerified ?? old.identityVerified
    value.verifiedSince = verifiedSince ?? old.verifiedSince
    value.affiliate = affiliate ?? old.affiliate
    value.learnMore = learnMore ?? old.learnMore
    return value
  }
}

public struct FollowingContextPage: Sendable, Equatable {
  public let users: [UserPatch]
  public let relationships: [RelationshipPatch]
  public let totalCount: Int?
  public let nextCursor: String?
  public let issues: [DecodeIssue]

  public init(
    users: [UserPatch],
    relationships: [RelationshipPatch],
    totalCount: Int?,
    nextCursor: String?,
    issues: [DecodeIssue]
  ) {
    self.users = users
    self.relationships = relationships
    self.totalCount = totalCount
    self.nextCursor = nextCursor
    self.issues = issues
  }
}
