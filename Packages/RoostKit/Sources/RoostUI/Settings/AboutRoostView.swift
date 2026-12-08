package import Foundation
import RoostDomain
package import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

struct AboutRoostView: View {
  let preferences: PreferencesModel
  let updates: AppUpdateModel
  @Environment(\.openURL) private var openURL
  @Environment(\.readingDiagnostics.metricArchive) private var metricArchive

  var body: some View {
    Form {
      Section {
        header
      }
      .listRowBackground(Color.clear)
      Section {
        updateRow
        Toggle(
          "Check for updates on launch",
          isOn: Binding(
            get: { preferences.checkUpdatesOnLaunch },
            set: { preferences.set(.checkUpdatesOnLaunch, value: $0 ? "on" : "off") })
        )
        .disabled(!preferences.canWrite(.checkUpdatesOnLaunch))
        .accessibilityIdentifier("about-check-updates-on-launch")
      }
      Section {
        linkRow("Source code", url: updates.sourceCodeURL, identifier: "about-source-code")
        linkRow("Report an issue", url: updates.issuesURL, identifier: "about-report-issue")
        if metricArchive != nil {
          NavigationLink(value: AppRoute.setting(.diagnostics)) {
            Text("Diagnostics").foregroundStyle(.primary)
          }
          .accessibilityIdentifier("open-diagnostics")
        }
      }
    }
    #if os(iOS)
      .listStyle(.insetGrouped)
    #endif
    .navigationTitle("About")
    #if os(iOS)
      .navigationBarTitleDisplayMode(.inline)
    #endif
    .accessibilityIdentifier("about-roost")
    .alert(
      "Update available",
      isPresented: Binding(
        get: { updates.manualAlertRelease != nil },
        set: { if !$0 { updates.manualAlertRelease = nil } }),
      presenting: updates.manualAlertRelease
    ) { release in
      Button("View on GitHub") { openURL(release.releaseURL) }
      Button("Later", role: .cancel) {}
    } message: { release in
      Text("Roost \(release.version.displayTag) is available on GitHub.")
    }
  }

  private var header: some View {
    VStack(spacing: 0) {
      RoostAppIcon(size: 96)
      Text(verbatim: updates.displayVersionWithBuild)
        .font(.callout)
        .foregroundStyle(.primary)
        .padding(.top, 14)
        .accessibilityIdentifier("about-version")
      Text("Open-source, free, native, ad-free")
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .padding(.top, 4)
        .accessibilityIdentifier("about-description")
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 8)
  }

  /// A quiet check: the result reads under the title, and the button only says what it does.
  private var updateRow: some View {
    HStack(alignment: .center, spacing: 12) {
      VStack(alignment: .leading, spacing: 4) {
        Text("Check for updates")
        if let status = updateStatus {
          Text(status)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("about-update-status")
        }
      }
      Spacer(minLength: 12)
      Button {
        Task { await updates.checkManually() }
      } label: {
        if updates.checking {
          ProgressView().controlSize(.small).frame(minWidth: 44, minHeight: 44)
        } else {
          Text("Check").frame(minWidth: 44, minHeight: 44)
        }
      }
      .buttonStyle(.borderless)
      .disabled(updates.checking)
      .accessibilityIdentifier("about-check-updates")
    }
  }

  private func linkRow(_ title: LocalizedStringKey, url: URL, identifier: String) -> some View {
    Button {
      openURL(url)
    } label: {
      HStack(spacing: 12) {
        Text(title).foregroundStyle(.primary)
        Spacer(minLength: 12)
        Image(systemName: "arrow.up.right").font(.footnote.weight(.semibold))
          .foregroundStyle(.secondary)
      }
      .contentShape(Rectangle())
    }
    .accessibilityIdentifier(identifier)
  }

  private var updateStatus: LocalizedStringKey? {
    guard let outcome = updates.lastOutcome else { return nil }
    switch outcome {
    case .upToDate:
      return "You’re up to date."
    case .updateAvailable(let release):
      return "Update available: \(release.version.displayTag)"
    case .failed(.noRelease):
      return "No releases are available yet."
    case .failed(.rateLimited):
      return "Update checks are temporarily rate-limited. Try again later."
    case .failed(.network), .failed(.unexpectedResponse):
      return "Could not check for updates. Try again later."
    case .failed(.cancelled):
      return nil
    }
  }
}

/// Roost's app icon in the system's continuous squircle, as the Home Screen draws it; without
/// the asset, a bird on the accent color in the same shape. Decorative: the page names Roost.
package struct RoostAppIcon: View {
  let size: CGFloat
  @Environment(\.readingDisplay.accent) private var accent
  @Environment(\.displayScale) private var scale
  package init(size: CGFloat) { self.size = size }
  private var shape: RoundedRectangle {
    RoundedRectangle(cornerRadius: size * 0.2237, style: .continuous)
  }
  package var body: some View {
    icon
      .frame(width: size, height: size)
      .clipShape(shape)
      .overlay { shape.strokeBorder(.separator.opacity(0.7), lineWidth: 1 / max(1, scale)) }
      .accessibilityHidden(true)
  }
  @ViewBuilder private var icon: some View {
    #if canImport(UIKit)
      if UIImage(named: "AboutAppIcon") != nil {
        Image("AboutAppIcon", bundle: .main).resizable().scaledToFill()
      } else {
        fallback
      }
    #else
      fallback
    #endif
  }
  private var fallback: some View {
    ZStack {
      accent
      Image(systemName: "bird")
        .font(.system(size: size * 0.43, weight: .semibold))
        .foregroundStyle(.white)
    }
  }
}
