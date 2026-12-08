/// These two sources describe different settings. In particular, eligibility is not the
/// display switch, and a missing or new policy value never means Allow.
public nonisolated struct SensitiveMediaSettings: Sendable, Hashable, Codable {
  public enum Policy: String, Sendable, Codable {
    case allow = "Allow"
    case warn = "Warn"
    case hide = "Hide"
  }
  public var displaySensitiveMedia: Bool?
  public var canAllow: Bool?
  public var adult: Policy?
  public var other: Policy?
  public var violent: Policy?
  public init(
    displaySensitiveMedia: Bool? = nil, canAllow: Bool? = nil, adult: Policy? = nil,
    other: Policy? = nil, violent: Policy? = nil
  ) {
    self.displaySensitiveMedia = displaySensitiveMedia
    self.canAllow = canAllow
    self.adult = adult
    self.other = other
    self.violent = violent
  }
}
