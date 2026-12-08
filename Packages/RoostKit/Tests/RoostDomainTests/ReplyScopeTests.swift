import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

struct ReplyScopeTests {
  @Test func fiveAudiencesRoundTripAndMapToTheObservedWireModes() {
    let expected: [(ReplyPermission, ReplyControl, String?)] = [
      (.everyone, .everyone, nil),
      (.following, .accountsYouFollow, "Community"),
      (.network, .network, "MyNetwork"),
      (.mentioned, .mentionedOnly, "ByInvitation"),
      (.verified, .verified, "Verified"),
    ]
    for (permission, control, mode) in expected {
      #expect(permission.control == control)
      #expect(permission.creationMode == mode)
      #expect(ReplyPermission(control: control) == permission)
      #expect(ReplyPermission(rawValue: permission.rawValue) == permission)
    }
    #expect(ReplyPermission(control: .unavailable) == nil)
    #expect(ReplyPermission(control: .unsupported("FutureMode")) == nil)
    #expect(ReplyControl.unsupported("FutureMode").wireMode == "FutureMode")
    #expect(ReplyControl.unavailable.wireMode == nil)
  }

  @Test func creationOptionsDescribeBothDisclosureKindsAndReplyAudience() throws {
    let defaults = DraftPostOptions()
    #expect(defaults.isDefault && defaults.creationControl == nil && defaults.disclosure.isEmpty)
    let all = DraftPostOptions(reply: .network, madeWithAI: true, paidPartnership: true)
    #expect(!all.isDefault)
    #expect(all.creationControl == .object(["mode": .string("MyNetwork")]))
    #expect(
      all.disclosure
        == ContentDisclosure(paidPromotion: true, aiGeneratedMedia: true))
    let encoded = try JSONEncoder().encode(all)
    #expect(try JSONDecoder().decode(DraftPostOptions.self, from: encoded) == all)
    let everyone = DraftPostOptions()
    #expect(
      DraftPostOptions.disclosureChange(to: .init(paidPromotion: false, aiGeneratedMedia: true))
        == .add(.init(paidPromotion: false, aiGeneratedMedia: true)))
    #expect(
      DraftPostOptions.disclosureChange(to: everyone.disclosure)
        == .delete)
  }

  @Test func sensitiveWarningOrderIsTheEditorOrder() {
    #expect(
      MediaSensitiveWarning.ordered([.other, .adultContent])
        == [.adultContent, .other])
    #expect(
      MediaSensitiveWarning.ordered([.graphicViolence, .other, .adultContent])
        == [.adultContent, .graphicViolence, .other])
    #expect(
      MediaSensitiveWarning.allCases.map(\.rawValue)
        == ["adult_content", "graphic_violence", "other"])
    #expect(MediaSensitiveWarning(rawValue: "adult_content") == .adultContent)
    #expect(MediaSensitiveWarning(rawValue: "self_reported_ai_generated") == nil)
  }

  @Test func attachmentWarningAndUploadReceiptRoundTrip() throws {
    var attachment = DraftAttachment(
      relativePath: "attachments/a.jpg", contentType: "image/jpeg", byteCount: 12)
    #expect(attachment.sensitiveWarnings.isEmpty)
    attachment.setWarnings([.other, .adultContent])
    #expect(attachment.warnings == [.adultContent, .other])
    attachment.upload = UploadedMedia(
      mediaID: "synthetic-media", byteCount: 12, sha256: "digest", uploadedAt: Date(),
      altText: .confirmed("A cat"), category: "tweet_image",
      warning: .confirmed([.adultContent]))
    let decoded = try JSONDecoder().decode(
      DraftAttachment.self, from: JSONEncoder().encode(attachment))
    #expect(decoded == attachment)
    let legacy = try JSONDecoder().decode(
      DraftAttachment.self,
      from: Data(
        #"{"id":"00000000-0000-4000-8000-000000000001","relativePath":"x.jpg","contentType":"image/jpeg"}"#
          .utf8))
    #expect(legacy.sensitiveWarnings.isEmpty && legacy.warnings == nil)
  }

  @Test func postOptionIntentChecksAudienceDeclarationsAndWarningPresence() {
    let options = DraftPostOptions(reply: .network, madeWithAI: true, paidPartnership: true)
    let disclosure = ContentDisclosure(paidPromotion: true, aiGeneratedMedia: true)
    #expect(
      PostOptionIntent.matches(
        replyControl: .network, disclosure: .value(disclosure),
        contentWarningVisible: false, options: options, warnings: []))
    #expect(
      !PostOptionIntent.matches(
        replyControl: .everyone, disclosure: .value(disclosure),
        contentWarningVisible: false, options: options, warnings: []))
    #expect(
      !PostOptionIntent.matches(
        replyControl: .network,
        disclosure: .value(ContentDisclosure(paidPromotion: true, aiGeneratedMedia: false)),
        contentWarningVisible: false, options: options, warnings: []))
    #expect(
      !PostOptionIntent.matches(
        replyControl: .network, disclosure: .null,
        contentWarningVisible: false, options: options, warnings: []))
    #expect(
      PostOptionIntent.matches(
        replyControl: .network, disclosure: .value(disclosure),
        contentWarningVisible: true, options: options, warnings: [.adultContent]))
    #expect(
      !PostOptionIntent.matches(
        replyControl: .network, disclosure: .value(disclosure),
        contentWarningVisible: false, options: options, warnings: [.adultContent]))
    #expect(
      !PostOptionIntent.matches(
        replyControl: .network, disclosure: .value(disclosure),
        contentWarningVisible: true, options: options, warnings: []))
  }
}
