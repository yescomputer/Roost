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

  var body: some View {
    ReadingForm {
      Section {
        BrandHeader(detail: updates.versionDescription)
      }
      .listRowBackground(Color.clear)
      Section {
        updateRow
        readingPreferenceToggle(key: .checkUpdatesOnLaunch, preferences: preferences)
      }
      Section {
        ExternalLinkRow(title: "Source code", url: updates.sourceCodeURL)
          .accessibilityIdentifier("about-source-code")
        NavigationLink {
          ReportIssueView(updates: updates)
        } label: {
          Text("Report an issue").foregroundStyle(.primary)
        }
        .accessibilityIdentifier("about-report-issue")
        NavigationLink {
          OpenSourceLicensesView()
        } label: {
          Text("Open-source licenses").foregroundStyle(.primary)
        }
        .accessibilityIdentifier("about-open-source-licenses")
        // Diagnostics stays on the Settings page, beside About Roost; reporting an issue also
        // leads there, since that is when an export is needed.
      }
    }
    .navigationTitle("About Roost")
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

  /// A quiet check: the result reads under the title, and the button only says what it does.
  private var updateRow: some View {
    HStack(alignment: .center, spacing: ReadingStyle.columnSpacing) {
      VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
        Text("Check for updates")
        if let status = updateStatus {
          Group {
            if let tone = updateTone {
              StatusRow(tone: tone, Text(status)).labelStyle(.readingInline)
            } else {
              Text(status).font(.footnote).foregroundStyle(.secondary)
            }
          }
          .accessibilityIdentifier("about-update-status")
        }
      }
      Spacer(minLength: ReadingStyle.columnSpacing)
      Button {
        Task { await updates.checkManually() }
      } label: {
        if updates.checking {
          ProgressView().controlSize(.small).frame(
            minWidth: ReadingStyle.minimumTap, minHeight: ReadingStyle.minimumTap)
        } else {
          Text("Check").frame(minWidth: ReadingStyle.minimumTap, minHeight: ReadingStyle.minimumTap)
        }
      }
      .buttonStyle(.borderless)
      .disabled(updates.checking)
      .accessibilityIdentifier("about-check-updates")
    }
  }

  /// A finished check names how it went; a release or its absence is news, not a status.
  private var updateTone: NoticeTone? {
    switch updates.lastOutcome {
    case .upToDate: .success
    case .failed(.rateLimited), .failed(.network), .failed(.unexpectedResponse): .failure
    default: nil
    }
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

/// A settings row that leaves Roost for a web page.
struct ExternalLinkRow: View {
  let title: LocalizedStringKey
  let url: URL
  @Environment(\.openURL) private var openURL
  var body: some View {
    Button {
      openURL(url)
    } label: {
      HStack(spacing: ReadingStyle.columnSpacing) {
        Text(title).foregroundStyle(.primary)
        Spacer(minLength: ReadingStyle.columnSpacing)
        Image(systemName: "arrow.up.right").font(.footnote.weight(.semibold))
          .foregroundStyle(.secondary)
      }
      .contentShape(Rectangle())
    }
  }
}

/// Roost's icon over its name and what it is, as the welcome page and About open: the one brand
/// header. About adds the version under the name.
package struct BrandHeader: View {
  /// The icon's side, between a large avatar and a Home Screen icon.
  package static let iconSize: CGFloat = 80
  /// Between the header and an action under it, such as the welcome page's Sign in.
  package static let actionSpacing: CGFloat = 24
  let detail: String?
  package init(detail: String? = nil) { self.detail = detail }
  package var body: some View {
    VStack(spacing: ReadingStyle.rowTop) {
      RoostAppIcon(size: Self.iconSize)
      VStack(spacing: ReadingStyle.inlineGap) {
        Text(verbatim: "Roost").font(.title2.bold()).accessibilityAddTraits(.isHeader)
        if let detail {
          Text(verbatim: detail).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            .accessibilityIdentifier("about-version")
        }
        // On a page with little else the tagline is read, not glanced at: darker than secondary.
        Text("Open-source, free, native, ad-free").font(.subheadline)
          .foregroundStyle(Color.primary.opacity(0.75))
          .accessibilityIdentifier("brand-tagline")
      }
      .multilineTextAlignment(.center)
    }
    .frame(maxWidth: .infinity)
  }
}

/// Roost's app icon in the system's continuous squircle, as the Home Screen draws it; without
/// the asset, a bird on the accent color in the same shape. Decorative: the page names Roost.
package struct RoostAppIcon: View {
  let size: CGFloat
  @Environment(\.readingDisplay.accent) private var accent
  package init(size: CGFloat) { self.size = size }
  private var shape: RoundedRectangle {
    RoundedRectangle(cornerRadius: size * 0.2237, style: .continuous)
  }
  package var body: some View {
    icon
      .frame(width: size, height: size)
      .clipShape(shape)
      .hairline(in: shape)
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

private struct OpenSourceLicensesView: View {
  var body: some View {
    ReadingList {
      Section("Project license") {
        VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
          Text(verbatim: "Roost")
          Text(verbatim: "GNU General Public License v3.0 (GPL-3.0)")
            .font(.footnote).foregroundStyle(.secondary)
        }
      }
      Section("Third-party packages") {
        // A settings row (name, then a footnote line) with the license text under it.
        VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
          VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
            Text(verbatim: "GRDB.swift 7.12.1")
            Text(verbatim: "MIT License · Copyright (C) 2015-2026 Gwendal Roué")
              .font(.footnote).foregroundStyle(.secondary)
          }
          Text(
            verbatim: """
              Permission is hereby granted, free of charge, to any person obtaining a copy of this \
              software and associated documentation files (the "Software"), to deal in the Software \
              without restriction, including without limitation the rights to use, copy, modify, \
              merge, publish, distribute, sublicense, and/or sell copies of the Software, and to \
              permit persons to whom the Software is furnished to do so, subject to the following \
              conditions:

              The above copyright notice and this permission notice shall be included in all copies \
              or substantial portions of the Software.

              THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, \
              INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A \
              PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT \
              HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF \
              CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE \
              OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
              """
          )
          .font(.caption)
          .foregroundStyle(.secondary)
          .textSelection(.enabled)
        }
      }
    }
    .navigationTitle("Open-source licenses")
    #if os(iOS)
      .navigationBarTitleDisplayMode(.inline)
    #endif
    .accessibilityIdentifier("open-source-licenses")
  }
}
