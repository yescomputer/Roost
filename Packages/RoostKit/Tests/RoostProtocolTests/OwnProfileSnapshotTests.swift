import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

struct OwnProfileSnapshotTests {
  private let profile: NormalizationProfile

  init() throws {
    profile = try NormalizationProfile(
      name: "profile-edit", version: 2,
      timelinePath: ["user", "result"], indexUnit: .unicodeScalar)
  }

  private let owner = AccountRef(id: AccountID(userID: "synthetic-owner"), sessionGeneration: 1)
  @Test func ownerIdentityWebsiteExpansionAndPreservationMetadataAreRequired() throws {
    let data = try fixture("profile-edit-owner-synthetic", directory: "XGQL-439")
    let snapshot = try OwnProfileSnapshot.decode(
      try #require(data.at(["data"])), owner: owner,
      username: "synthetic_owner", profile: profile)
    #expect(snapshot.fields.website == "https://example.invalid/profile")
    #expect(snapshot.fields.name == "Synthetic profile")
    #expect(snapshot.birthdate?.day == 1 && snapshot.birthdate?.month == 2)
    #expect(snapshot.patch.website == .value(URL(string: "https://example.invalid/profile")!))
    #expect(throws: NormalizationError.unexpectedIdentity) {
      try OwnProfileSnapshot.decode(
        try #require(data.at(["data"])), owner: owner,
        username: "different_handle", profile: profile)
    }
    let other = AccountRef(id: AccountID(userID: "another-owner"), sessionGeneration: 1)
    #expect(throws: NormalizationError.unexpectedIdentity) {
      try OwnProfileSnapshot.decode(
        try #require(data.at(["data"])), owner: other,
        username: "synthetic_owner", profile: profile)
    }
  }
  @Test(arguments: [
    "profile-edit-bio-web", "profile-edit-website-set-web", "profile-edit-website-clear-web",
  ])
  func redactedBirthdaysAreUnknownAndNeverBecomeSaveDefaults(_ name: String) throws {
    let data = try #require(fixture(name, directory: "XGQL-439").at(["data"]))
    let id = try #require(data.at(["user", "result", "rest_id"])?.stringValue)
    let handle = try #require(data.at(["user", "result", "core", "screen_name"])?.stringValue)
    let owner = AccountRef(id: AccountID(userID: id), sessionGeneration: 1)
    #expect(
      data.at(["user", "result", "legacy_extended_profile", "birthdate"]) == .string("[redacted]"))
    // The captures redact other fields too; whenever one decodes, its birthday stays unknown.
    if let snapshot = try? OwnProfileSnapshot.decode(
      data, owner: owner, username: handle, profile: profile)
    {
      #expect(snapshot.birthdate == nil)
    }
    let synthetic = try fixture("profile-edit-owner-synthetic", directory: "XGQL-439")
    let redacted = replacing(
      ["user", "result", "legacy_extended_profile", "birthdate"], with: .string("[redacted]"),
      in: try #require(synthetic.at(["data"])))
    #expect(
      try OwnProfileSnapshot.decode(
        redacted, owner: self.owner, username: "synthetic_owner", profile: profile
      ).birthdate == nil)
  }

  /// An account that never filled in a bio, location, website, banner or birth date can still
  /// open its editor.
  @Test func absentOptionalProfileFieldsAreEmptyInsteadOfFailingTheEditor() throws {
    let data = try fixture("profile-edit-owner-synthetic", directory: "XGQL-439")
    var response = try #require(data.at(["data"]))
    for key in ["profile_bio", "location", "website", "banner", "legacy_extended_profile"] {
      response = removing(["user", "result", key], from: response)
    }
    let snapshot = try OwnProfileSnapshot.decode(
      response, owner: owner, username: "synthetic_owner", profile: profile)
    #expect(snapshot.fields.bio.isEmpty && snapshot.fields.location.isEmpty)
    #expect(snapshot.fields.website.isEmpty && snapshot.banner.isEmpty)
    #expect(snapshot.birthdate == nil)
    #expect(snapshot.fields.name == "Synthetic profile")
  }

  private func removing(_ path: [String], from value: JSONValue) -> JSONValue {
    replacing(path, with: nil, in: value)
  }

  private func replacing(_ path: [String], with replacement: JSONValue?, in value: JSONValue)
    -> JSONValue
  {
    guard let key = path.first, case .object(var object) = value else { return value }
    if path.count == 1 {
      object[key] = replacement
    } else if let child = object[key] {
      object[key] = replacing(Array(path.dropFirst()), with: replacement, in: child)
    }
    return .object(object)
  }
  @Test(arguments: ["profile-bio-web", "profile-website-set-web", "profile-website-clear-web"])
  func capturedAcknowledgementsConfirmOnlyTheMatchingOwner(_ name: String) throws {
    let data = try fixture(name, directory: "X-REST-02")
    let id = try #require(data.at(["id_str"])?.stringValue)
    try OwnProfileSnapshot.acknowledge(
      data,
      owner: AccountRef(id: AccountID(userID: id), sessionGeneration: 1))
    #expect(throws: NormalizationError.unexpectedIdentity) {
      try OwnProfileSnapshot.acknowledge(data, owner: owner)
    }
  }
  @Test(arguments: ["profile-error-synthetic", "profile-incomplete-synthetic"])
  func errorsAndIncompleteAcknowledgementsNeverConfirm(_ name: String) throws {
    #expect(throws: NormalizationError.unexpectedIdentity) {
      try OwnProfileSnapshot.acknowledge(fixture(name, directory: "X-REST-02"), owner: owner)
    }
  }
  private func fixture(_ name: String, directory: String) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json",
        subdirectory: "Fixtures/" + directory))
    return try #require(
      JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url)).at(["payload"]))
  }

  @Test func capturedBannerRemovalAcknowledgesOnlyTheMatchingOwner() throws {
    let data = try fixture("banner-remove-web", directory: "RWEB-042")
    let id = try #require(data.at(["id_str"])?.stringValue)
    try OwnProfileSnapshot.acknowledge(
      data, owner: AccountRef(id: AccountID(userID: id), sessionGeneration: 1))
    #expect(data.at(["profile_banner_url"]) == nil)
    for name in ["banner-remove-error-synthetic", "banner-remove-incomplete-synthetic"] {
      #expect(throws: NormalizationError.unexpectedIdentity) {
        try OwnProfileSnapshot.acknowledge(fixture(name, directory: "RWEB-042"), owner: owner)
      }
    }
  }

  @Test(arguments: ["X-REST-03", "X-REST-04"])
  func capturedImageAcknowledgementsIdentifyOnlyTheOwner(_ directory: String) throws {
    let name = directory == "X-REST-03" ? "avatar-ack-web" : "banner-ack-web"
    let data = try fixture(name, directory: directory)
    let id = try #require(data.at(["id_str"])?.stringValue)
    try OwnProfileSnapshot.acknowledge(
      data,
      owner: AccountRef(id: AccountID(userID: id), sessionGeneration: 1))
    #expect(throws: NormalizationError.unexpectedIdentity) {
      try OwnProfileSnapshot.acknowledge(data, owner: owner)
    }
  }
  @Test(arguments: [
    ("X-REST-03", "avatar-error-synthetic"), ("X-REST-03", "avatar-incomplete-synthetic"),
    ("X-REST-04", "banner-dimensions-web"), ("X-REST-04", "banner-incomplete-synthetic"),
  ])
  func failedImageAcknowledgementsDoNotConfirm(_ directory: String, _ name: String) throws {
    #expect(throws: NormalizationError.unexpectedIdentity) {
      try OwnProfileSnapshot.acknowledge(fixture(name, directory: directory), owner: owner)
    }
  }
  @Test(arguments: [
    ("profile-init-web", "profile-append-web", "profile-finalize-web"),
    ("banner-init-web", "banner-append-web", "banner-finalize-web"),
  ])
  func observedImageUploadStepsKeepOneOpaqueMediaIdentityAndEmptyAppend(
    _ initialName: String, _ appendName: String, _ finalName: String
  ) throws {
    let initial = try fixture(initialName, directory: "X-MEDIA-01")
    let append = try fixture(appendName, directory: "X-MEDIA-01")
    let final = try fixture(finalName, directory: "X-MEDIA-01")
    let id = try #require(initial.at(["media_id_string"])?.stringValue)
    #expect(final.at(["media_id_string"])?.stringValue == id)
    #expect(append == .null)
  }
}
