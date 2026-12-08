/// The content-warning category X attached to a post's media through the visibility wrapper.
/// Only the observed interstitial shape counts; an empty or unknown-only visibility object is
/// not evidence that a warning is active.
public struct PostMediaWarning: Sendable, Equatable, Codable {
  public let title: String?
  public let text: String?
  public init(title: String?, text: String?) {
    self.title = title
    self.text = text
  }
}
