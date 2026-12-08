import Foundation
import RoostDomain
import RoostIdentity
import Testing

@Suite struct PostMediaCompositionTests {
  private func media(_ type: String) -> DraftAttachment {
    DraftAttachment(relativePath: UUID().uuidString, contentType: type, byteCount: 100)
  }

  @Test func ordinaryFormsKeepTheirExactLimitsAndMixedIsClosed() {
    for types in [
      [], ["image/png"], Array(repeating: "image/jpeg", count: 4), ["image/gif"],
      ["video/mp4"],
    ] {
      #expect(PostMediaPolicy.ordinary.permits(types.map(media), target: .newPost))
    }
    for types in [
      ["image/png", "video/mp4"], ["video/mp4", "image/png"],
      ["image/png", "image/gif"], ["video/mp4", "video/mp4"],
      Array(repeating: "image/png", count: 5), ["video/mpeg"], ["application/octet-stream"],
    ] {
      #expect(!PostMediaPolicy.ordinary.permits(types.map(media), target: .newPost))
    }
  }

  @Test func additionalCapabilityDoesNotOpenOtherShapesOrTargets() {
    for types in [["image/png", "video/mp4"], ["video/quicktime", "image/heic"]] {
      let attachments = types.map(media)
      #expect(PostMediaComposition.classify(attachments) == .photoVideo)
      #expect(PostMediaPolicy.photoVideo.permits(attachments, target: .newPost))
      #expect(
        !PostMediaPolicy.photoVideo.permits(attachments, target: .reply(PostIdentity(postID: "p"))))
      #expect(
        !PostMediaPolicy.photoVideo.permits(attachments, target: .quote(PostIdentity(postID: "p"))))
    }
    for types in [
      ["image/png", "image/png", "video/mp4"], ["image/png", "image/gif"],
      ["image/gif", "video/mp4"], ["video/mp4", "video/mp4"],
      ["image/png", "image/gif", "video/mp4"],
    ] {
      #expect(!PostMediaPolicy.photoVideo.permits(types.map(media), target: .newPost))
    }
  }
  @Test func additionalPhotosCapabilityKeepsExactShapesAndTargets() {
    for types in [
      ["image/png", "video/mp4", "image/jpeg"],
      ["video/mp4", "image/png", "image/jpeg", "image/png"],
    ] {
      let attachments = types.map(media)
      #expect(PostMediaComposition.classify(attachments) == .photoVideo)
      #expect(PostMediaPolicy.photosVideo.permits(attachments, target: .newPost))
      #expect(!PostMediaPolicy.photoVideo.permits(attachments, target: .newPost))
      for target in [
        DraftTarget.reply(PostIdentity(postID: "p")), .quote(PostIdentity(postID: "p")),
        .community(CommunityDraftTarget(id: "c", name: "Community", broadcast: true)),
      ] {
        #expect(!PostMediaPolicy.photosVideo.permits(attachments, target: target))
      }
    }
    for types in [
      ["image/png", "image/jpeg", "image/png", "image/jpeg", "video/mp4"],
      ["image/png", "video/mp4", "video/mp4"], ["image/gif", "image/png", "video/mp4"],
    ] {
      #expect(!PostMediaPolicy.photosVideo.permits(types.map(media), target: .newPost))
    }
  }
  @Test func entryCapabilitiesAreIndependentAndInvalidCountsStayClosed() {
    let parent = PostIdentity(postID: "opaque-parent")
    let pair = [media("video/mp4"), media("image/png")]
    let four = pair + [media("image/jpeg"), media("image/png")]
    let quoteOnly = PostMediaPolicy(newPostMaximum: 0, replyMaximum: 0, quoteMaximum: 4)
    #expect(quoteOnly.permits(four, target: .quote(parent)))
    #expect(!quoteOnly.permits(pair, target: .newPost))
    #expect(!quoteOnly.permits(pair, target: .reply(parent)))
    let replyOnly = PostMediaPolicy(newPostMaximum: 0, replyMaximum: 2, quoteMaximum: 0)
    #expect(replyOnly.permits(pair, target: .reply(parent)))
    #expect(!replyOnly.permits(four, target: .reply(parent)))
    #expect(!replyOnly.permits(pair, target: .quote(parent)))
    for count in [-1, 1, 3, 5] {
      let policy = PostMediaPolicy(newPostMaximum: count, replyMaximum: count, quoteMaximum: count)
      #expect(!policy.permits(pair, target: .reply(parent)))
      #expect(!policy.permits(pair, target: .quote(parent)))
    }
    #expect(!quoteOnly.permits(pair, target: .quote(PostIdentity(postID: ""))))
  }

}
