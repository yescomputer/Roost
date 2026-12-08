import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPlatform
import RoostProtocol
import Testing

struct ProfileEditFieldsTests {
  private func baseline(website: String, birthdate: Bool = true) -> OwnProfileSnapshot {
    let owner = AccountRef(id: AccountID(userID: "synthetic"), sessionGeneration: 1)
    return OwnProfileSnapshot(
      owner: owner, username: "synthetic",
      fields: OwnProfileFields(name: "Profile", bio: "Text", location: "", website: website),
      birthdate: birthdate
        ? ProfileBirthdate(
          day: 1, month: 2, year: 1990, visibility: "self", yearVisibility: "self") : nil,
      avatar: "", banner: "",
      patch: UserPatch(id: UserIdentity(userID: "synthetic"), fetchedAt: Date()))
  }
  @Test func preservesBirthdayAndOnlyOmitsAnEmptyUnchangedWebsite() throws {
    let original = baseline(website: "")
    var fields = original.fields
    fields.bio = "A + B & 中文"
    let values = try ReviewedProfileEditing.fields(fields, preserving: original)
    let wire = String(decoding: FormEncoder.encode(values), as: UTF8.self)
    #expect(try FormEncoder.decode(wire) == values)
    let dictionary = Dictionary(uniqueKeysWithValues: values.map { ($0.name, $0.value) })
    #expect(dictionary["displayNameMaxLength"] == "50")
    #expect(dictionary["birthdate_day"] == "1" && dictionary["birthdate_year"] == "1990")
    #expect(dictionary["birthdate_visibility"] == "self")
    #expect(dictionary["url"] == nil)
    let clearing = try ReviewedProfileEditing.fields(
      fields, preserving: baseline(website: "https://example.invalid/"))
    #expect(clearing.first { $0.name == "url" }?.value == "")
    fields.website = "https://example.invalid/"
    #expect(
      try ReviewedProfileEditing.fields(fields, preserving: original).first { $0.name == "url" }?
        .value == fields.website)
  }
  @Test func anUnknownBirthdayIsNotSent() throws {
    let original = baseline(website: "", birthdate: false)
    var fields = original.fields
    fields.bio = "Changed"
    let values = try ReviewedProfileEditing.fields(fields, preserving: original)
    #expect(!values.contains { $0.name.hasPrefix("birthdate") })
    #expect(values.contains { $0.name == "description" && $0.value == "Changed" })
  }
  @Test func invalidFieldsNeverBuildAProfileWrite() throws {
    let original = baseline(website: "")
    for invalid in [
      "javascript:alert(1)", "https://user:password@example.invalid/",
      "https://example.invalid/a b",
    ] {
      var fields = original.fields
      fields.website = invalid
      #expect(!ProfileEditValidation.valid(fields))
      #expect(throws: ProfileEditingError.invalidFields) {
        try ReviewedProfileEditing.fields(fields, preserving: original)
      }
    }
    var fields = original.fields
    fields.name = String(repeating: "😀", count: 26)
    #expect(!ProfileEditValidation.valid(fields))
    fields.name = "   "
    #expect(!ProfileEditValidation.valid(fields))
    fields.name = "Valid"
    fields.bio = String(repeating: "a", count: 161)
    #expect(!ProfileEditValidation.valid(fields))
  }
}
