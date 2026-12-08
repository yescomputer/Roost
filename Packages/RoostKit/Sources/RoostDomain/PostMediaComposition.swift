import RoostIdentity

/// Exact supported shapes for an ordinary post. An array of media IDs does not authorize
/// every combination; the additional photo/video form needs an explicit reviewed capability.
public enum PostMediaComposition: Sendable, Equatable {
  case text, photos, gif, video, photoVideo

  public static func classify(_ attachments: [DraftAttachment]) -> Self? {
    guard attachments.count <= 4 else { return nil }
    if attachments.isEmpty { return .text }
    var photos = 0
    var gifs = 0
    var videos = 0
    for attachment in attachments {
      switch attachment.contentType {
      case "image/png", "image/jpeg", "image/heic", "image/heif": photos += 1
      case "image/gif": gifs += 1
      case "video/mp4", "video/quicktime": videos += 1
      default: return nil
      }
    }
    if photos == attachments.count { return .photos }
    if attachments.count == 1 { return gifs == 1 ? .gif : .video }
    if (1...3).contains(photos), videos == 1, gifs == 0 { return .photoVideo }
    return nil
  }
}

public struct PostMediaPolicy: Sendable, Equatable {
  public static let ordinary = Self(maximum: 0)
  /// Exactly one photo and one ordinary video in a new post; all other mixed forms stay closed.
  public static let photoVideo = Self(maximum: 2)
  /// One ordinary video and up to three photos, only in a new post.
  public static let photosVideo = Self(maximum: 4)
  public let maximumPhotoVideoAttachmentCount: Int
  public let maximumReplyPhotoVideoAttachmentCount: Int
  public let maximumQuotePhotoVideoAttachmentCount: Int
  public let maximumCommunityPhotoVideoAttachmentCount: Int
  private init(maximum: Int) {
    self.init(newPostMaximum: maximum, replyMaximum: 0, quoteMaximum: 0)
  }
  /// Each entry receives its separately reviewed capability. This does not infer permission
  /// from the maximum for independent new posts; the publisher still validates its target.
  public init(
    newPostMaximum: Int, replyMaximum: Int, quoteMaximum: Int, communityMaximum: Int = 0
  ) {
    maximumPhotoVideoAttachmentCount = [0, 2, 4].contains(newPostMaximum) ? newPostMaximum : 0
    maximumReplyPhotoVideoAttachmentCount = [0, 2, 4].contains(replyMaximum) ? replyMaximum : 0
    maximumQuotePhotoVideoAttachmentCount = [0, 2, 4].contains(quoteMaximum) ? quoteMaximum : 0
    maximumCommunityPhotoVideoAttachmentCount =
      [0, 2, 4].contains(communityMaximum) ? communityMaximum : 0
  }

  public func maximumPhotoVideoAttachmentCount(for target: DraftTarget) -> Int {
    switch target {
    case .newPost: maximumPhotoVideoAttachmentCount
    case .reply(let post) where !post.postID.isEmpty: maximumReplyPhotoVideoAttachmentCount
    case .quote(let post) where !post.postID.isEmpty: maximumQuotePhotoVideoAttachmentCount
    case .community(let community) where community.isValid:
      maximumCommunityPhotoVideoAttachmentCount
    default: 0
    }
  }

  public func permits(_ attachments: [DraftAttachment], target: DraftTarget) -> Bool {
    guard let composition = PostMediaComposition.classify(attachments) else { return false }
    if case .community = target, composition != .photoVideo { return composition == .text }
    if composition == .photoVideo {
      let maximum = maximumPhotoVideoAttachmentCount(for: target)
      return maximum > 0 && attachments.count <= maximum
    }
    return true
  }
}
