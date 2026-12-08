import Foundation
public import RoostDomain
public import RoostIdentity

extension OwnProfileSnapshot {
  /// The modern UserByScreenName shape observed for the owner's editing form. Identity fields
  /// are required; an absent bio, location, website or banner is empty, and an absent or
  /// incomplete birth date is unknown.
  public static func decode(
    _ response: JSONValue, owner: AccountRef, username: String,
    profile: NormalizationProfile
  ) throws -> Self {
    guard let user = response.at(profile.timelinePath),
      user.at(["__typename"])?.stringValue == "User",
      user.at(["rest_id"])?.stringValue == owner.id.userID,
      let handle = user.at(["core", "screen_name"])?.stringValue,
      handle.caseInsensitiveCompare(username) == .orderedSame,
      let name = user.at(["core", "name"])?.stringValue,
      let avatar = user.at(["avatar", "image_url"])?.stringValue
    else { throw NormalizationError.unexpectedIdentity }
    let bio = user.at(["profile_bio", "description"])?.stringValue ?? ""
    let location = user.at(["location", "location"])?.stringValue ?? ""
    let rawURL = user.at(["website", "url"])?.stringValue ?? ""
    let banner = user.at(["banner", "image_url"])?.stringValue ?? ""
    let query = QueryIdentity(account: owner.id, timeline: .userLookup, owner: username)
    let batch = try UserProfileNormalizer.normalize(
      response, profile: profile,
      context: NormalizationContext(
        query: query, direction: .refresh, responseRevision: UUID().uuidString))
    guard let patch = batch.entities.users.first, patch.id.userID == owner.id.userID else {
      throw NormalizationError.unexpectedIdentity
    }
    let website: String
    if rawURL.isEmpty {
      website = ""
    } else {
      let matching = (user.at(["profile_bio", "entities", "url", "urls"])?.arrayValue ?? [])
        .filter { $0.at(["url"])?.stringValue == rawURL }
      guard matching.count == 1,
        let expanded = matching[0].at(["expanded_url"])?.stringValue
      else { throw NormalizationError.unexpectedIdentity }
      website = expanded
    }
    return Self(
      owner: owner, username: handle,
      fields: OwnProfileFields(name: name, bio: bio, location: location, website: website),
      birthdate: birthdate(user.at(["legacy_extended_profile", "birthdate"])),
      avatar: avatar, banner: banner, patch: patch)
  }

  private static func birthdate(_ value: JSONValue?) -> ProfileBirthdate? {
    guard let value,
      let day = value.at(["day"])?.integerValue, (1...31).contains(day),
      let month = value.at(["month"])?.integerValue, (1...12).contains(month),
      let year = value.at(["year"])?.integerValue, (1...9999).contains(year),
      let visibility = value.at(["visibility"])?.stringValue, !visibility.isEmpty,
      let yearVisibility = value.at(["year_visibility"])?.stringValue, !yearVisibility.isEmpty
    else { return nil }
    return ProfileBirthdate(
      day: day, month: month, year: year, visibility: visibility, yearVisibility: yearVisibility)
  }

  public static func acknowledge(_ response: JSONValue, owner: AccountRef) throws {
    guard response.at(["id_str"])?.stringValue == owner.id.userID,
      response.at(["errors"])?.arrayValue?.isEmpty != false
    else { throw NormalizationError.unexpectedIdentity }
  }
}
