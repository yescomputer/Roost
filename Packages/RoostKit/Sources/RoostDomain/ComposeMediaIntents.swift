public import Foundation
public import RoostIdentity

/// A GIF chosen from X's own search. There is no local copy: the picker keeps the provider's
/// addresses, and the upload step sends only `sourceURL`, which X fetches server-side.
public struct DraftRemoteGif: Sendable, Equatable, Codable {
  public let provider: GifProvider
  /// The provider's asset id, without the observed `giphy_` prefix.
  public let assetID: String
  /// The address sent as `source_url`; always a reviewed GIPHY media host.
  public let sourceURL: URL
  /// The thumbnail the picker and the draft row show.
  public let previewURL: URL
  public let thumbnailURL: URL?
  /// X's own description of the result at selection time; the editor may change it.
  public let originalAltText: String?
  public let width: Int?
  public let height: Int?
  public init?(
    provider: GifProvider, assetID: String, sourceURL: URL, previewURL: URL, thumbnailURL: URL?,
    originalAltText: String?, width: Int?, height: Int?
  ) {
    guard !assetID.isEmpty, assetID.count <= 128,
      GifMediaURL.parse(sourceURL.absoluteString) == sourceURL,
      GifMediaURL.parse(previewURL.absoluteString) == previewURL,
      thumbnailURL.map({ GifMediaURL.parse($0.absoluteString) == $0 }) ?? true,
      originalAltText.map({ PhotoAltText.remaining($0) >= 0 }) ?? true
    else { return nil }
    self.provider = provider
    self.assetID = assetID
    self.sourceURL = sourceURL
    self.previewURL = previewURL
    self.thumbnailURL = thumbnailURL
    self.originalAltText = originalAltText
    self.width = width
    self.height = height
  }

  public init?(candidate: GifCandidate) {
    self.init(
      provider: candidate.provider, assetID: candidate.assetID, sourceURL: candidate.sourceURL,
      previewURL: candidate.previewURL, thumbnailURL: candidate.thumbnailURL,
      originalAltText: candidate.altText, width: candidate.width, height: candidate.height)
  }
}

/// The source of a video that another post published, chosen from that post's share menu.
/// X resolves it server-side from the post's own `/video/1` address, so the draft keeps only
/// those identities and the address; it never downloads or re-uploads the video.
public struct DraftVideoSource: Sendable, Equatable, Codable {
  public let post: PostIdentity
  public let author: UserIdentity
  public let username: String
  public let url: URL
  public init?(post: PostIdentity, author: UserIdentity, username: String?) {
    guard !post.postID.isEmpty, post.postID.count <= 64, !author.userID.isEmpty,
      let username, !username.isEmpty, username.count <= 15,
      username.utf8.allSatisfy({
        (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95
      }),
      let url = URL(
        string: "https://x.com/\(username)/status/\(post.postID)/video/1"),
      url.host == "x.com"
    else { return nil }
    self.post = post
    self.author = author
    self.username = username
    self.url = url
  }

  /// The text X's own composer submits: the person's comment plus the source address. An
  /// address already written by hand is not added twice.
  public func compose(_ text: String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let url = url.absoluteString
    guard !trimmed.contains(url) else { return trimmed }
    return trimmed.isEmpty ? url : trimmed + " " + url
  }
}

/// Which reviewed creation shape this draft needs. Only the observed cases exist, so a draft
/// can never ask for an unreviewed combination.
public enum DraftCreationIntent: Sendable, Equatable {
  case plain
  case taggedPhotos
  case remoteGif
  case sourceVideo

  public var isDefault: Bool { self == .plain }
}
