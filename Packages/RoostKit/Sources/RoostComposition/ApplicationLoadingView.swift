import RoostUI
import SwiftUI

struct ApplicationLoadingView: View {
  let state: ApplicationLoadState
  let stage: ApplicationLoadStage
  let cancel: () -> Void
  let retry: () -> Void

  var body: some View {
    ScrollView {
      VStack(spacing: 20) {
        switch state {
        case .failed:
          ContentUnavailableView {
            Label("Unable to load accounts", systemImage: "externaldrive.badge.exclamationmark")
          } description: {
            Text("Your saved data has been kept. Unlock the device and try again.")
          } actions: {
            Button("Retry", action: retry).accessibilityIdentifier("retry-startup")
          }
        case .cancelled:
          ContentUnavailableView {
            Label("Loading stopped.", systemImage: "pause.circle")
          } description: {
            Text("Your saved data has been kept. Continue when you’re ready.")
          } actions: {
            Button("Continue", action: retry).accessibilityIdentifier("continue-startup")
          }
        case .cancelling:
          ProgressView("Stopping…")
          Text("Finishing the current storage step to keep your saved data safe.")
            .foregroundStyle(.secondary)
        case .loading, .ready:
          switch stage {
          case .database: ProgressView("Opening saved data…")
          case .accounts: ProgressView("Loading accounts…")
          case .preferences: ProgressView("Loading preferences…")
          }
          Text("This may take longer after an update.").foregroundStyle(.secondary)
          Button("Cancel", action: cancel).accessibilityIdentifier("cancel-startup")
        }
      }
      .multilineTextAlignment(.center)
      .frame(maxWidth: 540)
      .padding(ReadingStyle.pageInset).frame(maxWidth: .infinity)
    }
    .defaultScrollAnchor(.center)
    .accessibilityIdentifier("application-startup")
  }
}
