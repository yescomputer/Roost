import RoostDomain
import RoostIdentity
import RoostMedia
import Testing

@testable import RoostApplication
@testable import RoostLive
@testable import RoostPlatform

struct PublishingFailureCategoryTests {
  @Test func preparationStorageFailuresAreNotReportedAsInvalidInput() {
    #expect(PublishFailure.classify(PublishingError.unavailable) == .unavailable)
    #expect(PublishFailure.classify(PublishingError.rejected) == .serviceRejection)
    #expect(PublishFailure.classify(CommunityPostingError.unavailable) == .unavailable)
    #expect(PublishFailure.classify(CommunityPostingError.membershipChanged) == .changed)
    #expect(PublishFailure.classify(CommunityPostingError.unconfirmed) == .unconfirmed)
    #expect(PublishFailure.classify(PhotoPreparationError.storageFailed) == .storage)
    #expect(PublishFailure.classify(VideoPreparationError.storageFailed) == .storage)
    #expect(PublishFailure.classify(GIFPreparationError.storageFailed) == .storage)
    #expect(PublishFailure.classify(VideoPreparationError.exportFailed) == .preparation)
    #expect(PublishFailure.classify(VideoPreparationError.outputTooLarge) == .tooLarge)
    #expect(PublishFailure.classify(PhotoPreparationError.unreadableImage) == .invalidInput)
  }
}
