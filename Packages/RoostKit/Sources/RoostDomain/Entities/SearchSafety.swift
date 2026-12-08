public enum SearchSafetySetting: String, Sendable, CaseIterable { case blocking, filtering }

public struct SearchSafety: Sendable, Equatable, Codable {
  public let optInBlocking: Bool
  public let optInFiltering: Bool
  public init(optInBlocking: Bool, optInFiltering: Bool) {
    self.optInBlocking = optInBlocking
    self.optInFiltering = optInFiltering
  }
  public func changing(_ setting: SearchSafetySetting, enabled: Bool) -> Self {
    Self(
      optInBlocking: setting == .blocking ? enabled : optInBlocking,
      optInFiltering: setting == .filtering ? enabled : optInFiltering)
  }
}
