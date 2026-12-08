public import RoostIdentity

/// Editable text only. Read-only birthday metadata is never persisted with an editing receipt.
public struct OwnProfileFields: Sendable, Equatable, Codable {
  public var name: String
  public var bio: String
  public var location: String
  public var website: String
  public init(name: String, bio: String, location: String, website: String) {
    self.name = name
    self.bio = bio
    self.location = location
    self.website = website
  }
}

/// The official form sends these fields even when only the bio changes. Preserve known values
/// from the fresh, identity-checked lookup; a profile without a birth date sends none, and
/// missing fields never become a guessed birthday.
public struct ProfileBirthdate: Sendable, Equatable {
  public let day: Int64
  public let month: Int64
  public let year: Int64
  public let visibility: String
  public let yearVisibility: String
  public init(day: Int64, month: Int64, year: Int64, visibility: String, yearVisibility: String) {
    self.day = day
    self.month = month
    self.year = year
    self.visibility = visibility
    self.yearVisibility = yearVisibility
  }
}

public struct OwnProfileSnapshot: Sendable, Equatable {
  public let owner: AccountRef
  public let username: String
  public let fields: OwnProfileFields
  public let birthdate: ProfileBirthdate?
  public let avatar: String
  public let banner: String
  public let patch: UserPatch

  public init(
    owner: AccountRef, username: String, fields: OwnProfileFields, birthdate: ProfileBirthdate?,
    avatar: String, banner: String, patch: UserPatch
  ) {
    self.owner = owner
    self.username = username
    self.fields = fields
    self.birthdate = birthdate
    self.avatar = avatar
    self.banner = banner
    self.patch = patch
  }

  public func matchesBaseline(_ other: Self) -> Bool {
    owner == other.owner && username == other.username && fields == other.fields
      && birthdate == other.birthdate && avatar == other.avatar && banner == other.banner
  }
}
