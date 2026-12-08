import SwiftUI

/// Explicit inputs keep window navigation out of the page's large row builder.
struct TimelineWindowGapView: View {
  let canReadEarlier: Bool
  let isLoading: Bool
  let load: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
      Text("Earlier results are outside this window.")
        .font(.footnote).foregroundStyle(.secondary)
      Button(action: load) {
        if canReadEarlier { Text("Load earlier results") } else { Text("Return to beginning") }
      }.buttonStyle(.bordered)
        .disabled(isLoading)
        .accessibilityIdentifier("timeline-earlier-window")
    }.padding(.vertical)
  }
}
