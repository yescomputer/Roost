import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostNetworking
import RoostProtocol
import Testing

@testable import RoostLive
@testable import RoostPlatform

struct ChoiceImageContractFixtureTests {
  private func fixture(_ name: String) throws -> JSONValue {
    let file = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/ChoiceImagePoll"))
    let wrapper = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: file))
    return try #require(wrapper.at(["payload"]))
  }

  @Test func confirmedCardAndPostShareTheExactRedactedIdentity() throws {
    let creation = try PollCardCreation.decode(fixture("card-confirmed"), httpStatus: 200)
    let post = try fixture("post-confirmed")
    let identity = try LivePostPublisher.confirmChoiceImagePoll(post, cardURI: creation.cardURI)
    #expect(!identity.postID.isEmpty)
    for name in ["card-rejected", "card-missing-uri"] {
      #expect(throws: (any Error).self) {
        try PollCardCreation.decode(fixture(name), httpStatus: 200)
      }
    }
    for name in ["post-missing-id", "post-wrong-card"] {
      #expect(throws: PublishingError.rejected) {
        try LivePostPublisher.confirmChoiceImagePoll(fixture(name), cardURI: creation.cardURI)
      }
    }
    func containsIdentity(_ value: JSONValue) -> Bool {
      if value.at(["rest_id"]) == .string(identity.postID) { return true }
      return value.objectValue?.values.contains(where: containsIdentity)
        ?? value.arrayValue?.contains(where: containsIdentity) ?? false
    }
    #expect(containsIdentity(try fixture("detail-redacted")))
  }

  @Test func cardImageUploadKeepsItsOwnCategoryAndFinalizedIdentity() throws {
    let initialized = try fixture("upload-init-web")
    let finalized = try fixture("upload-finalize-web")
    let id = try #require(initialized.at(["media_id_string"])?.stringValue)
    #expect(finalized.at(["media_id_string"]) == .string(id))
    #expect(try LiveMediaUploadCommands.processing(finalized) == .succeeded)
    let appended = try fixture("upload-append-web")
    #expect(appended.at(["httpStatus"]) == .integer(204) && appended.at(["body"]) == .null)
    let browser = try BrowserProfile(
      userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime)
    let profile = try #require(ReviewedChoiceImageUploadCatalog().upload(browser: browser))
    #expect(profile.endpoint.key.profileVersion == 7)
    #expect(profile.includesOriginalMD5 && !profile.usesAppendMulti && !profile.requiresProcessing)
    let url = try profile.address([
      "command": "INIT", "media_type": "image/png", "media_category": "card_image",
      "total_bytes": "5000000",
    ])
    #expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.count == 4)
    for (mediaType, category) in [("image/jpeg", "card_image"), ("image/png", "tweet_image")] {
      #expect(throws: (any Error).self) {
        try profile.address([
          "command": "INIT", "media_type": mediaType, "media_category": category,
          "total_bytes": "1",
        ])
      }
    }
  }
}
