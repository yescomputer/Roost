import Foundation
import RoostDomain
import RoostLive
import RoostMedia
import Testing

@testable import RoostContracts
@testable import RoostUI

struct FeatureAvailabilityTests {
  @Test func productionSnapshotKeepsEachExistingReviewedEntryAndMediaShape() {
    let current = ServiceCapabilities(mode: .live)
    #expect(current.canPublish)
    #expect(current.canVote)
    #expect(current.canPinTimelines)
    #expect(current.canFollowLists)
    #expect(current.canJoinCommunities)
    #expect(current.managesLists)
    #expect(current.canChangeUser)
    #expect(current.canEditProfile)
    #expect(current.replyPermissions)
    #expect(current.profilePostPins)
    #expect(current.hiddenReplies)
    #expect(current.canReportPosts)
    #expect(current.mediaPolicy.maximumPhotoVideoAttachmentCount == 4)
    #expect(current.mediaPolicy.maximumReplyPhotoVideoAttachmentCount == 4)
    #expect(current.mediaPolicy.maximumQuotePhotoVideoAttachmentCount == 4)
    #expect(current.mediaPolicy.maximumCommunityPhotoVideoAttachmentCount == 0)
    #expect(current.threadMediaPolicy.maximumPhotoVideoAttachmentCount == 4)
    #expect(current.threadMediaPolicy.maximumReplyPhotoVideoAttachmentCount == 4)
    #expect(current.threadMediaPolicy.maximumQuotePhotoVideoAttachmentCount == 0)
  }

  @Test func missingReviewsDoNotEnableLiveFeatures() {
    let missing = ServiceCapabilities(mode: .live, reviewed: [])
    #expect(!missing.canPublish)
    #expect(!missing.canReadEditHistory)
    #expect(!missing.canVote)
    #expect(!missing.managesLists)
    #expect(!missing.canEditProfile)
    #expect(!missing.replyPermissions)
    #expect(!missing.uploads.gif)
    #expect(!missing.uploads.video)
    #expect(missing.mediaPolicy == .ordinary)
    #expect(missing.threadMediaPolicy == .ordinary)

  }

  @Test func incompleteFamiliesRemainClosed() {
    let records = EndpointRegistry.bundled.reviewed
    let noDetail = ServiceCapabilities(
      mode: .live, reviewed: records.filter { $0.id != "XGQL-440.web.1" })
    #expect(!noDetail.replyPermissions)
    #expect(!noDetail.profilePostPins)
    #expect(!noDetail.hiddenReplies)
    #expect(!noDetail.canReportPosts)
    let noThreadContinuation = ServiceCapabilities(
      mode: .live, reviewed: records.filter { $0.id != "XGQL-317.web.10" })
    #expect(noThreadContinuation.threadMediaPolicy == .ordinary)
    #expect(noThreadContinuation.mediaPolicy.maximumPhotoVideoAttachmentCount == 4)
  }

  @Test func localDraftPreparationCannotGrantRemoteFeatures() {
    let local = ServiceCapabilities(mode: .local)
    #expect(!local.canPublish)
    #expect(!local.canReadPostQuotes)
    #expect(!local.canVote)
    #expect(!local.canPinTimelines)
    #expect(!local.canChangeUser)
    #expect(!local.canEditProfile)
    #expect(!local.canReportPosts)
    #expect(local.mediaPolicy == .ordinary)
    #expect(
      local.uploads.category(
        DraftAttachment(relativePath: "photo", contentType: "image/jpeg", byteCount: 1), .post)
        == "tweet_image")
    #expect(
      local.uploads.category(
        DraftAttachment(relativePath: "photo", contentType: "image/jpeg", byteCount: 1),
        .message(conversationID: "synthetic")) == nil)
  }

  #if DEBUG
    @Test func syntheticAdaptersAreExplicitAndDoNotInventPostManagementOrLiveRights() {
      let synthetic = ServiceCapabilities(mode: .synthetic, reviewed: [])
      #expect(synthetic.canPublish)
      #expect(synthetic.canReadProfileArticles)
      #expect(synthetic.canVote)
      #expect(synthetic.canEditProfile)
      #expect(synthetic.uploads.gif)
      #expect(synthetic.uploads.video)
      #expect(synthetic.mediaPolicy.maximumCommunityPhotoVideoAttachmentCount == 4)
      #expect(!synthetic.replyPermissions)
      #expect(!synthetic.profilePostPins)
      #expect(!synthetic.hiddenReplies)
      #expect(!synthetic.canReportPosts)
    }
  #endif
}
