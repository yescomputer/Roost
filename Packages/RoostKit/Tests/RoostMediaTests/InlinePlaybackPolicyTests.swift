import RoostDomain
import RoostMedia
import RoostProtocol
import Testing

struct InlinePlaybackPolicyTests {
  private let normal = MediaEnvironment(
    isExpensive: false, isConstrained: false, isLowPower: false, connection: .wifi)
  @Test func onlyVisibleActiveVideosAndGIFsAutoplayOnWifi() {
    for kind in [MediaKind.video, .animatedGIF, .image, .unknown("future")] {
      for visible in [false, true] {
        for active in [false, true] {
          #expect(
            InlinePlaybackPolicy.permits(
              kind: kind, visible: visible, active: active, requested: false, paused: false,
              reduceMotion: false, environment: normal)
              == ([MediaKind.video, .animatedGIF].contains(kind) && visible && active))
        }
      }
    }
  }
  @Test func allAutoplayChoicesRequireTheActualInterfaceAndRespectResourceRestrictions() {
    for kind in [MediaKind.video, .animatedGIF] {
      for choice in [MediaAutoplay.wifi, .always, .never] {
        for interface in [MediaConnection.wifi, .cellular, .wired, .other, .unknown] {
          let environment = MediaEnvironment(
            isExpensive: true, isConstrained: false, isLowPower: false, connection: interface)
          let allowed = choice == .always || (choice == .wifi && interface == .wifi)
          #expect(
            InlinePlaybackPolicy.permits(
              kind: kind, visible: true, active: true, requested: false, paused: false,
              reduceMotion: false, environment: environment, autoplay: choice) == allowed)
          #expect(
            InlinePlaybackPolicy.permits(
              kind: kind, visible: true, active: true, requested: true, paused: false,
              reduceMotion: false, environment: environment, autoplay: choice))
        }
      }
    }
    for blocked in [
      MediaEnvironment(
        isExpensive: false, isConstrained: true, isLowPower: false, connection: .wifi),
      MediaEnvironment(
        isExpensive: false, isConstrained: false, isLowPower: true, connection: .wifi),
      MediaEnvironment(
        isExpensive: false, isConstrained: false, isLowPower: false, connection: .wifi,
        isConnected: false),
    ] {
      #expect(
        !InlinePlaybackPolicy.permits(
          kind: .video, visible: true, active: true, requested: false, paused: false,
          reduceMotion: false, environment: blocked, autoplay: .always))
    }
  }

  @Test func motionAndNetworkPreferencesSuppressAutomaticDownloadsButAllowDeliberatePlayback() {
    let limited = [
      MediaEnvironment(isExpensive: true, isConstrained: false, isLowPower: false),
      MediaEnvironment(isExpensive: false, isConstrained: true, isLowPower: false),
      MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: true),
    ]
    for environment in limited {
      #expect(
        !InlinePlaybackPolicy.permits(
          kind: .animatedGIF, visible: true, active: true, requested: false, paused: false,
          reduceMotion: false, environment: environment))
      #expect(
        InlinePlaybackPolicy.permits(
          kind: .video, visible: true, active: true, requested: true, paused: false,
          reduceMotion: true, environment: environment))
      #expect(InlinePlaybackPolicy.peakBitRate(environment) != nil)
    }
    #expect(
      !InlinePlaybackPolicy.permits(
        kind: .animatedGIF, visible: true, active: true, requested: false, paused: false,
        reduceMotion: true, environment: normal))
    #expect(InlinePlaybackPolicy.peakBitRate(normal) == nil)
  }
  @Test func systemVideoAutoplayPreferenceStopsGIFsButAllowsAnExplicitRequest() {
    for requested in [false, true] {
      #expect(
        InlinePlaybackPolicy.permits(
          kind: .animatedGIF, visible: true, active: true,
          requested: requested, paused: false, reduceMotion: false, environment: normal,
          systemAutoplayEnabled: false) == requested)
    }
  }
  @Test func explicitPauseAndLeavingTheScreenAlwaysWin() {
    for (visible, active, paused) in [
      (false, true, false), (true, false, false), (true, true, true),
    ] {
      #expect(
        !InlinePlaybackPolicy.permits(
          kind: .video, visible: visible, active: active, requested: true, paused: paused,
          reduceMotion: false, environment: normal))
    }
  }
}
