#if canImport(UIKit)
  import RoostIdentity
  import RoostText
  import SwiftUI

  /// How much of a post's length is used, as one ring in an editor's tools: the ring fills as the
  /// text grows, in the secondary colour while there is room; within `warningThreshold` of the
  /// limit the number left shows beside it in orange, and past the limit the ring and the
  /// (negative) number turn red. VoiceOver reads "n left" or "n over". Every editor shows the
  /// count this way, in the same place in its tools.
  struct ComposerRemainingCount: View {
    let remaining: Int?
    let identifier: String
    var limit = PostLength.limit
    /// The account the editor writes as; its limits open from the count when they can be read.
    let owner: AccountRef
    @ScaledMetric(relativeTo: .caption) private var diameter: CGFloat = 20
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.readingServices.composeCapabilities) private var capabilities
    @State private var showsLimits = false

    /// The count shows as a number from this many characters before the limit.
    static let warningThreshold = 20

    /// The scene's limits model, only when it belongs to the editor's account: another
    /// account's read never shows here.
    private var limits: ComposeCapabilitiesModel? {
      guard let capabilities, capabilities.owner == owner, capabilities.isAvailable
      else { return nil }
      return capabilities
    }

    /// In an editor whose account can read its limits, the count opens them.
    var body: some View {
      if let limits {
        Button {
          showsLimits = true
        } label: {
          count.minimumTapTarget()
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("Shows this account's posting limits."))
        .sheet(isPresented: $showsLimits) { ComposeCapabilitiesPanel(model: limits) }
      } else {
        count
      }
    }

    @ViewBuilder private var count: some View {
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
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(remaining >= 0 ? Text("\(remaining) left") : Text("\(-remaining) over"))
        .accessibilityIdentifier(identifier)
      } else {
        // Long text is still being measured: a spinner in the ring's place.
        ProgressView().controlSize(.small)
          .frame(width: diameter, height: diameter)
          .accessibilityLabel("Counting characters")
          .accessibilityIdentifier(identifier)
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
