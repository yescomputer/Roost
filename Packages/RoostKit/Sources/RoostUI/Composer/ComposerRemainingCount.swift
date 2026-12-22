import Foundation
import RoostIdentity

/// VoiceOver semantics for the composer remaining-character indicator.
///
/// When the posting account's limits can be opened, the control follows Roost's other valued
/// buttons (`PostActionBar`, ALT badge, sort menus): its label names what activating it opens
/// ("Account limits"), its value reports the remaining or over count, and its hint describes the
/// action. When limits are unavailable or belong to another account, it stays read-only text with
/// only the count as its label and no value or button hint.
nonisolated struct ComposerRemainingCountAccessibility {
  let isInteractive: Bool
  let label: LocalizedStringResource
  let value: LocalizedStringResource?
  let hint: LocalizedStringResource?

  static func resolve(
    remaining: Int?,
    opensLimits: Bool,
    locale: Locale = .current,
    bundle: LocalizedStringResource.BundleDescription = .main
  ) -> Self {
    let status = countText(remaining, locale: locale, bundle: bundle)
    if opensLimits {
      return Self(
        isInteractive: true,
        label: LocalizedStringResource("Account limits", locale: locale, bundle: bundle),
        value: status,
        hint: LocalizedStringResource("Shows account limits.", locale: locale, bundle: bundle))
    }
    return Self(isInteractive: false, label: status, value: nil, hint: nil)
  }

  static func countText(
    _ remaining: Int?,
    locale: Locale = .current,
    bundle: LocalizedStringResource.BundleDescription = .main
  ) -> LocalizedStringResource {
    guard let remaining else {
      return LocalizedStringResource("Counting characters", locale: locale, bundle: bundle)
    }
    if remaining >= 0 {
      return LocalizedStringResource(
        "\(remaining) characters left", locale: locale, bundle: bundle)
    }
    return LocalizedStringResource(
      "\(-remaining) characters over", locale: locale, bundle: bundle)
  }

  @MainActor static func opensLimits(
    owner: AccountRef, capabilities: ComposeCapabilitiesModel?
  ) -> Bool {
    guard let capabilities, capabilities.owner == owner, capabilities.isAvailable
    else { return false }
    return true
  }
}

#if canImport(UIKit)
  import RoostText
  import SwiftUI

  /// The way to the account's posting limits that says so: the count's ring opens them too, but
  /// a ring alone does not look like something to tap.
  struct ComposerLimitsRow: View {
    let owner: AccountRef
    @Environment(\.readingServices.composeCapabilities) private var capabilities
    @State private var shown = false
    var body: some View {
      if let capabilities,
        ComposerRemainingCountAccessibility.opensLimits(owner: owner, capabilities: capabilities)
      {
        Button {
          shown = true
        } label: {
          HStack(spacing: ReadingStyle.columnSpacing) {
            Text("Account limits")
            Spacer(minLength: ReadingStyle.columnSpacing)
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
              .foregroundStyle(.tertiary).accessibilityHidden(true)
          }
          .frame(minHeight: ReadingStyle.minimumTap).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("composer-account-limits")
        .sheet(isPresented: $shown) { ComposeCapabilitiesPanel(model: capabilities) }
      }
    }
  }

  /// How much of a post's length is used, as one ring in an editor's tools: the ring fills as the
  /// text grows, in the secondary colour while there is room; within `warningThreshold` of the
  /// limit the number left shows beside it in orange, and past the limit the ring and the
  /// (negative) number turn red. Every editor shows the count this way, in the same place in its
  /// tools.
  struct ComposerRemainingCount: View {
    let remaining: Int?
    let identifier: String
    var limit = PostLength.limit
    /// The account the editor writes as; its limits open from the count when they can be read.
    let owner: AccountRef
    @ScaledMetric(relativeTo: .caption) private var diameter: CGFloat = 20
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    @Environment(\.readingServices.composeCapabilities) private var capabilities
    @State private var showsLimits = false

    /// The count shows as a number from this many characters before the limit.
    static let warningThreshold = 20

    /// The scene's limits model, only when it belongs to the editor's account: another
    /// account's read never shows here.
    private var limits: ComposeCapabilitiesModel? {
      guard
        ComposerRemainingCountAccessibility.opensLimits(
          owner: owner, capabilities: capabilities)
      else { return nil }
      return capabilities
    }

    /// In an editor whose account can read its limits, the count opens them.
    var body: some View {
      let spoken = ComposerRemainingCountAccessibility.resolve(
        remaining: remaining, opensLimits: limits != nil, locale: locale)
      if let limits {
        Button {
          showsLimits = true
        } label: {
          visual.minimumTapTarget()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(spoken.label))
        .accessibilityValue(spoken.value.map(Text.init) ?? Text(verbatim: ""))
        .accessibilityHint(spoken.hint.map(Text.init) ?? Text(verbatim: ""))
        .accessibilityIdentifier(identifier)
        .sheet(isPresented: $showsLimits) { ComposeCapabilitiesPanel(model: limits) }
      } else {
        visual
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(Text(spoken.label))
          .accessibilityIdentifier(identifier)
      }
    }

    @ViewBuilder private var visual: some View {
      if let remaining {
        HStack(spacing: ReadingStyle.inlineGap) {
          if remaining <= Self.warningThreshold {
            Text(verbatim: "\(remaining)")
              .font(.caption.weight(.medium).monospacedDigit())
              .foregroundStyle(Self.color(remaining))
              .contentTransition(.numericText(value: Double(remaining)))
              .transition(.opacity)
          }
          ring(remaining)
        }
        .animation(ReadingStyle.motion(reduced: reduceMotion), value: remaining)
      } else {
        // Long text is still being measured: a spinner in the ring's place.
        ProgressView().controlSize(.small)
          .frame(width: diameter, height: diameter)
      }
    }

    private func ring(_ remaining: Int) -> some View {
      let used = Double(limit - remaining) / Double(max(1, limit))
      let line = max(2, diameter / 9)
      return ZStack {
        Circle().stroke(.quaternary, lineWidth: line)
        Circle().trim(from: 0, to: min(1, max(0, used)))
          .stroke(Self.color(remaining), style: StrokeStyle(lineWidth: line, lineCap: .round))
          .rotationEffect(.degrees(-90))
      }
      .padding(line / 2)
      .frame(width: diameter, height: diameter)
    }

    /// Secondary while there is room, orange near the limit, red past it.
    static func color(_ remaining: Int) -> Color {
      if remaining < 0 { return .red }
      return remaining <= warningThreshold ? .orange : .secondary
    }
  }
#endif
