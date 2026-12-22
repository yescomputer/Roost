import SwiftUI

/// Explicit inputs keep window navigation out of the page's large row builder.
struct TimelineWindowGapView: View {
  let canReadEarlier: Bool
  let isLoading: Bool
  let load: () -> Void

  var body: some View {
    // Centred, as the list's other paging and retry controls are.
    VStack(spacing: 0) {
      Text("Newer posts above were put away to keep scrolling smooth.")
        .font(.footnote).foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
      Button(action: load) {
        if canReadEarlier { Text("Load earlier results") } else { Text("Return to beginning") }
      }.pagingAction()
        .disabled(isLoading)
        .accessibilityIdentifier("timeline-earlier-window")
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, ReadingStyle.rowTop)
  }
}
