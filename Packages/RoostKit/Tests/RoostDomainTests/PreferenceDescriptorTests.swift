import RoostDomain
import RoostIdentity
import Testing

@Suite("Preference descriptors")
struct PreferenceDescriptorTests {
  @Test("Every PreferenceKey descriptor preserves scope, valid default, and invalid rejection")
  func exhaustiveKeyDescriptors() {
    #expect(PreferenceKey.allCases.count == 50)
    let account = AccountScopePair.sample
    for key in PreferenceKey.allCases {
      let descriptor = key.descriptor
      #expect(descriptor.key == key)
      #expect(key.isDevice == descriptor.isDevice)
      #expect(key.defaultValue == descriptor.defaultValue)
      #expect(key.accepts(key.defaultValue))
      #expect(key.accepts(.device) == key.isDevice)
      #expect(key.accepts(.account(account)) == !key.isDevice)
      #expect(!key.accepts("__roost_invalid_preference_value__"))
    }
  }

  @Test("Typed Preference reads and decodes values with fallback to default")
  func typedPreferenceRead() {
    let appearance = Preference(.appearance, domain: .device, default: AppAppearance.system)
    let empty = PreferenceSnapshot(scope: .device, values: [:])
    #expect(appearance.read(from: empty) == .system)
    let dark = PreferenceSnapshot(
      scope: .device, values: [.appearance: AppAppearance.dark.rawValue])
    #expect(appearance.read(from: dark) == .dark)
    let corrupt = PreferenceSnapshot(scope: .device, values: [.appearance: "bogus"])
    #expect(appearance.read(from: corrupt) == .system)
  }

  @Test("Loadable preserves previous values across loading and failure transitions")
  func loadableStateTransitions() {
    var state: Loadable<Int> = .idle
    #expect(state.value == nil)
    #expect(!state.isLoading)
    #expect(!state.isFailed)

    state = .loading()
    #expect(state.isLoading)
    #expect(state.value == nil)

    state = .loaded(42)
    #expect(state.value == 42)
    #expect(!state.isLoading)

    state = .failed(previous: 42)
    #expect(state.isFailed)
    #expect(state.value == 42)
  }
}

private enum AccountScopePair {
  static let sample = AccountID(userID: "1")
}
