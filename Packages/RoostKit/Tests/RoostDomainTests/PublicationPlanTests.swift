import RoostDomain
import RoostIdentity
import Testing

@Suite("Publication plan")
struct PublicationPlanTests {
  private let owner = AccountID(userID: "42")

  @Test("Plain text draft is valid and supports creation options")
  func plainTextDraft() {
    let draft = Draft(owner: owner, target: .newPost, text: "Hello Roost")
    let plan = PublicationPlan.evaluate(
      draft: draft, isThreadItem: false, mediaPolicy: .ordinary,
      hasAnimatedUploader: true, hasVideoUploader: true)
    #expect(plan.isValidForPublish)
    #expect(plan.creationOptionsSupported)
    #expect(plan.replyAudienceSupported)
    #expect(!plan.isMixedMedia)
  }

  @Test("Reply target rejects non-everyone reply audience while allowing disclosures")
  func replyTargetOptions() {
    var draft = Draft(owner: owner, target: .reply(PostIdentity(postID: "99")), text: "Replying")
    draft.options.madeWithAI = true
    let allowed = PublicationPlan.evaluate(
      draft: draft, isThreadItem: false, mediaPolicy: .ordinary,
      hasAnimatedUploader: true, hasVideoUploader: true)
    #expect(allowed.creationOptionsSupported)
    #expect(!allowed.replyAudienceSupported)
    #expect(allowed.isValidForPublish)

    draft.options.reply = .mentioned
    let rejected = PublicationPlan.evaluate(
      draft: draft, isThreadItem: false, mediaPolicy: .ordinary,
      hasAnimatedUploader: true, hasVideoUploader: true)
    #expect(rejected.issues.contains(.unsupportedReplyAudience))
  }

  @Test("Mixed photo+video draft forbids non-default options and requires video uploader")
  func mixedMediaPreflight() {
    let photo = DraftAttachment(relativePath: "a.jpg", contentType: "image/jpeg", byteCount: 100)
    let video = DraftAttachment(relativePath: "b.mp4", contentType: "video/mp4", byteCount: 200)
    var draft = Draft(owner: owner, target: .newPost, text: "Mix", attachments: [photo, video])
    draft.options.madeWithAI = true
    let plan = PublicationPlan.evaluate(
      draft: draft, isThreadItem: false,
      mediaPolicy: PostMediaPolicy(newPostMaximum: 4, replyMaximum: 4, quoteMaximum: 4),
      hasAnimatedUploader: true, hasVideoUploader: false)
    #expect(plan.isMixedMedia)
    #expect(plan.issues.contains(.mixedMediaWithOptions))
    #expect(plan.issues.contains(.videoUploaderUnavailable))
  }

  @Test("Community draft requires non-empty text")
  func communityRequiresText() {
    let target = DraftTarget.community(
      CommunityDraftTarget(id: "c1", name: "Swift", broadcast: false))
    let draft = Draft(owner: owner, target: target, text: "   ")
    let plan = PublicationPlan.evaluate(
      draft: draft, isThreadItem: false, mediaPolicy: .ordinary,
      hasAnimatedUploader: true, hasVideoUploader: true)
    #expect(plan.isCommunityDraft)
    #expect(plan.issues.contains(.communityRequiresText))
  }
}
