import SwiftUI

/// Explicit inputs keep window navigation out of the page's large row builder.
struct TimelineWindowGapView: View {
  let canReadEarlier: Bool
  let isLoading: Bool
  let load: () -> Void

  var body: some View {
    // Centred, as the list's other paging and retry controls are.
    VStack(spacing: ReadingStyle.columnSpacing) {
      Text("Earlier results are outside this window.")
        .font(.footnote).foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
      Button(action: load) {
        if canReadEarlier { Text("Load earlier results") } else { Text("Return to beginning") }
      }.buttonStyle(.bordered)
        .disabled(isLoading)
        .accessibilityIdentifier("timeline-earlier-window")
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, ReadingStyle.rowTop)
  }
}
