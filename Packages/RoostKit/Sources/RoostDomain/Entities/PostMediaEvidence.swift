/// One person tagged on a photo: the identity X returned and the handle it stated. The handle
/// is what the tagging search must confirm again before a create.
public struct PostMediaTag: Sendable, Codable, Equatable, Identifiable {
  public var id: String { userID }
  public let userID: String
  public let username: String
  public init(userID: String, username: String) {
    self.userID = userID
    self.username = username
  }
}

public struct PostMediaEvidence: Sendable, Codable, Equatable {
  public enum Kind: String, Sendable, Codable {
    case photo, video
    case animatedGIF = "animated_gif"
  }
  public let id: String
  public let kind: Kind
  public let altText: String?
  /// Photo tags the author added. Nil is unknown (an older receipt or a response that stated
  /// no tags); an empty array is an explicitly untagged photo.
  public let taggedPeople: [PostMediaTag]?
  /// The source post and author of an attached Post Video. Nil for the author's own media.
  public let videoSource: VideoSource?
  public var taggedUserIDs: [String]? { taggedPeople?.map(\.userID) }
  public init(
    id: String, kind: Kind, altText: String? = nil, taggedPeople: [PostMediaTag]? = nil,
    videoSource: VideoSource? = nil
  ) {
    self.id = id
    self.kind = kind
    self.altText = altText
    self.taggedPeople = taggedPeople
    self.videoSource = videoSource
  }

  /// The observed origin of another post's video: the source post and its author.
  public struct VideoSource: Sendable, Codable, Equatable {
    public let postID: String
    public let authorID: String
    public init(postID: String, authorID: String) {
      self.postID = postID
      self.authorID = authorID
    }
  }
}
