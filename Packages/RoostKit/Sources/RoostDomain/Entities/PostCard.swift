public import Foundation

/// A supplied web link, optionally accompanied by a supported preview. Cards never imply actions.
public struct PostCard: Sendable, Equatable, Codable {
  public enum Kind: Sendable, Equatable, Codable {
    case summary, summaryLargeImage, poll, audioSpace, broadcast
    case unknown(String)
  }
  public struct Image: Sendable, Equatable, Codable {
    public let url: URL
    public let width: Int?
    public let height: Int?
    public let alt: String?
    public init(url: URL, width: Int?, height: Int?, alt: String?) {
      self.url = url
      self.width = width
      self.height = height
      self.alt = alt
    }
  }
  public let kind: Kind
  public let url: URL
  public let title: String?
  public let summary: String?
  public let image: Image?
  public let poll: PostPoll?
  /// Opaque Space or Broadcast identifier when carried by `3691233323:audiospace` or `broadcast`.
  public let targetID: String?
  /// The site's display domain (`vanity_url`, else `domain`), shown in place of a `t.co` host.
  /// Display text only: the card always opens `url`.
  public let domain: String?
  public init(
    kind: Kind, url: URL, title: String? = nil, summary: String? = nil, image: Image? = nil,
    poll: PostPoll? = nil, targetID: String? = nil, domain: String? = nil
  ) {
    self.kind = kind
    self.url = url
    self.title = title
    self.summary = summary
    self.image = image
    self.poll = poll
    self.targetID = targetID
    self.domain = domain
  }

  public func replacingPoll(_ poll: PostPoll) -> PostCard {
    PostCard(
      kind: kind, url: url, title: title, summary: summary, image: image, poll: poll,
      targetID: targetID, domain: domain)
  }
}
