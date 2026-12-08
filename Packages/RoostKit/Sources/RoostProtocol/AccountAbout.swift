import Foundation
public import RoostDomain
public import RoostIdentity
import RoostText

extension AccountAbout {
  public static func decode(_ response: JSONValue, user: UserIdentity, username: String) throws
    -> Self
  {
    guard response.at(["errors"])?.arrayValue?.isEmpty != false,
      let raw = response.at(["user_result_by_screen_name", "result"]),
      raw.at(["__typename"])?.stringValue == "User",
      raw.at(["rest_id"])?.stringValue == user.userID,
      let name = raw.at(["core", "screen_name"])?.stringValue,
      name.caseInsensitiveCompare(username) == .orderedSame
    else { throw NormalizationError.unexpectedIdentity }
    let about = raw.at(["about_profile"])
    func text(_ value: JSONValue?) -> String? {
      guard let value = value?.stringValue, !value.isEmpty else { return nil }
      return value
    }
    func number(_ value: JSONValue?) -> Int? {
      let n =
        value?.integerValue.flatMap(Int.init(exactly:)) ?? value?.stringValue.flatMap(Int.init)
      return n.flatMap { $0 >= 0 ? $0 : nil }
    }
    func milliseconds(_ value: JSONValue?) -> Date? {
      number(value).map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }
    let parser = DateFormatter()
    parser.locale = Locale(identifier: "en_US_POSIX")
    parser.dateFormat = "EEE MMM dd HH:mm:ss Z yyyy"
    return Self(
      user: user, username: name,
      createdAt: text(raw.at(["core", "created_at"])).flatMap(parser.date(from:)),
      basedIn: text(about?.at(["account_based_in"])),
      countryAccurate: about?.at(["created_country_accurate"])?.boolValue,
      locationAccurate: about?.at(["location_accurate"])?.boolValue,
      source: text(about?.at(["source"])),
      usernameChanges: number(about?.at(["username_changes", "count"])),
      usernameChangedAt: milliseconds(about?.at(["username_changes", "last_changed_at_msec"])),
      blueVerified: raw.at(["is_blue_verified"])?.boolValue,
      verified: raw.at(["verification", "verified"])?.boolValue,
      identityVerified: raw.at(["verification_info", "is_identity_verified"])?.boolValue,
      verifiedSince: milliseconds(raw.at(["verification_info", "reason", "verified_since_msec"])),
      affiliate: text(about?.at(["affiliate_username"])),
      learnMore: safeLink(text(about?.at(["learn_more_url"]))))
  }
}

extension FollowingContextPage {
  public static func decode(_ response: JSONValue, owner: AccountRef, target: UserIdentity) throws
    -> Self
  {
    guard response.at(["errors"])?.arrayValue?.isEmpty != false,
      let rows = response.at(["users"])?.arrayValue,
      owner.id.provider == target.provider, target.userID != owner.id.userID
    else { throw NormalizationError.missingTimeline }
    let profile = try NormalizationProfile(
      name: "following-context", version: 1, timelinePath: [], indexUnit: .unicodeScalar)
    var state = NormalizationState(
      profile: profile,
      context: NormalizationContext(
        query: QueryIdentity(
          account: owner.id, timeline: .userDirectory, owner: target.userID, child: "known"),
        direction: .refresh, responseRevision: UUID().uuidString))
    for row in rows { _ = state.user(row) }
    var users: [UserPatch] = []
    for patch in state.entities.users {
      if let index = users.firstIndex(where: { $0.id == patch.id }) {
        let old = users[index]
        var merged = Self.merge(patch, old: old)
        if case .value(.unavailable) = old.visibility { merged.visibility = old.visibility }
        if case .value(.unavailable) = patch.visibility { merged.visibility = patch.visibility }
        users[index] = merged
      } else {
        users.append(patch)
      }
    }
    let count = response.at(["total_count"])?.integerValue.flatMap(Int.init(exactly:)).flatMap {
      $0 >= 0 ? $0 : nil
    }
    let next = response.at(["next_cursor_str"])?.stringValue
    guard rows.isEmpty || !users.isEmpty else { throw NormalizationError.malformedInstructions }
    return Self(
      users: users, relationships: state.entities.relationships, totalCount: count,
      nextCursor: next.flatMap { $0.isEmpty || $0 == "0" ? nil : $0 }, issues: state.issues)
  }

  private static func merge(_ patch: UserPatch, old: UserPatch) -> UserPatch {
    func known<T: Sendable>(_ field: FieldInput<T>, _ previous: FieldInput<T>) -> FieldInput<T> {
      if case .value = field { return field }
      return previous
    }
    var result = patch
    result.name = known(patch.name, old.name)
    result.username = known(patch.username, old.username)
    result.avatarURL = known(patch.avatarURL, old.avatarURL)
    result.bio = known(patch.bio, old.bio)
    result.bannerURL = known(patch.bannerURL, old.bannerURL)
    result.location = known(patch.location, old.location)
    result.website = known(patch.website, old.website)
    result.joinedAt = known(patch.joinedAt, old.joinedAt)
    result.protected = known(patch.protected, old.protected)
    result.followers = known(patch.followers, old.followers)
    result.following = known(patch.following, old.following)
    result.posts = known(patch.posts, old.posts)
    result.visibility = known(patch.visibility, old.visibility)
    return result
  }
}
