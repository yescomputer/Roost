#if canImport(UIKit)
  import RoostDomain
  import RoostIdentity
  import SwiftUI

  /// Settings, as the account drawer opens it on the current tab: what the account chooses for
  /// itself, what this device keeps for every account, and what protects and keeps the app's
  /// data. Muted and blocked accounts are on Filters and muting, with the other ways of hiding.
  struct SettingsOverviewPage: View {
    let account: AccountRef
    let username: String?
    /// How many accounts are signed in on this device.
    let accountCount: Int
    let reading: ReadingServices
    let settings: SettingsServices

    var body: some View {
      ReadingList {
        Section {
          ContentPreferenceRows()
        } header: {
          Text("Content preferences")
        } footer: {
          // With one account there is no other account these could be confused with.
          if accountCount >= 2 {
            if let username {
              Text("Only applies to @\(username)")
            } else {
              Text("Only applies to this account")
            }
          }
        }
        Section("App settings") { AppSettingsRows() }
        Section("Data") { DataRows() }
        Section { AboutRows() }
      }
      .listStyle(.insetGrouped)
      .accessibilityIdentifier("settings-page")
      .task(id: account) {
        if reading.preferences.deviceState == .idle { await reading.preferences.loadDevice() }
        guard !Task.isCancelled else { return }
        reading.preferences.select(account)
      }
    }
  }
#endif
