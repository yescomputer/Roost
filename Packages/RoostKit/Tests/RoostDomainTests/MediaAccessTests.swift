import RoostDomain
import Testing

struct MediaAccessTests {
  private let warning = PostMediaWarning(title: "Content warning", text: nil)

  private func access(
    warning: PostMediaWarning? = nil, sensitive: Bool? = nil, settings: SensitiveMediaSettings?
  ) -> MediaAccess {
    MediaAccess(
      warning: warning, isRevealed: false, possiblySensitive: sensitive, settings: settings)
  }

  @Test func theDeviceChoiceShowsBothMarksWhateverXHasSwitchedOffOrNotAnswered() {
    let choices = [
      SensitiveMediaSettings(showsOnDevice: true),
      SensitiveMediaSettings(
        displaySensitiveMedia: false, canAllow: true, adult: .warn, other: .warn, violent: .warn,
        showsOnDevice: true),
    ]
    for settings in choices {
      for shown in [
        access(warning: warning, settings: settings), access(sensitive: true, settings: settings),
      ] {
        #expect(shown.isAllowed && !shown.isMasked && shown.canExport)
      }
    }
  }

  @Test func aRefusalByXStillMasks() {
    let refusals = [
      SensitiveMediaSettings(canAllow: false, showsOnDevice: true),
      SensitiveMediaSettings(canAllow: true, adult: .hide, showsOnDevice: true),
      SensitiveMediaSettings(canAllow: true, other: .hide, showsOnDevice: true),
      SensitiveMediaSettings(canAllow: true, violent: .hide, showsOnDevice: true),
    ]
    for settings in refusals {
      #expect(access(warning: warning, settings: settings).isMasked)
      #expect(access(sensitive: true, settings: settings).isMasked)
      #expect(!access(sensitive: true, settings: settings).canExport)
    }
  }

  @Test func withoutTheDeviceChoiceXDecides() {
    let on = SensitiveMediaSettings(
      displaySensitiveMedia: true, canAllow: true, adult: .allow, other: .allow, violent: .warn)
    var off = on
    off.displaySensitiveMedia = false
    #expect(access(sensitive: true, settings: on).isAllowed)
    #expect(access(warning: warning, settings: on).isMasked)
    #expect(access(sensitive: true, settings: off).isMasked)
    #expect(access(sensitive: true, settings: SensitiveMediaSettings()).isMasked)
    #expect(access(sensitive: true, settings: nil).isMasked)
    #expect(access(settings: nil).isAllowed)
  }
}
