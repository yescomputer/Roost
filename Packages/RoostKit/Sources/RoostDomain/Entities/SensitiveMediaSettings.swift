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
  /// This device's own choice to show sensitive media, never a value read from X.
  public var showsOnDevice: Bool
  /// X does not let this account show sensitive media, or hides one of its categories.
  /// Unknown values are not a refusal.
  public var isRefusedByX: Bool {
    canAllow == false || adult == .hide || other == .hide || violent == .hide
  }
  public init(
    displaySensitiveMedia: Bool? = nil, canAllow: Bool? = nil, adult: Policy? = nil,
    other: Policy? = nil, violent: Policy? = nil, showsOnDevice: Bool = false
  ) {
    self.displaySensitiveMedia = displaySensitiveMedia
    self.canAllow = canAllow
    self.adult = adult
    self.other = other
    self.violent = violent
    self.showsOnDevice = showsOnDevice
  }
}
