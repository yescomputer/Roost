public import RoostDomain

/// Local presentation policy, independent of any remote contract or download availability.
public enum InlinePlaybackPolicy {
  public static func permits(
    kind: MediaKind, visible: Bool, active: Bool, requested: Bool, paused: Bool,
    reduceMotion: Bool, environment: MediaEnvironment, systemAutoplayEnabled: Bool = true,
    autoplay: MediaAutoplay = .wifi
  ) -> Bool {
    guard visible, active, !paused, kind == .video || kind == .animatedGIF else { return false }
    if requested { return true }
    guard systemAutoplayEnabled, !reduceMotion, !environment.isConstrained,
      !environment.isLowPower, environment.isConnected
    else { return false }
    return autoplay == .always || (autoplay == .wifi && environment.connection == .wifi)
  }
  public static func peakBitRate(_ environment: MediaEnvironment) -> Double? {
    if environment.isConstrained { return 500_000 }
    if environment.isExpensive || environment.isLowPower { return 1_000_000 }
    return nil
  }
}
