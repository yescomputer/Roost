/// Confirms only a newly created card. This receipt never means a post was published.
public struct PollCardCreation: Sendable, Equatable {
  public let cardURI: String
  package init(cardURI: String) { self.cardURI = cardURI }
}
