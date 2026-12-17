import RoostUI
import SwiftUI

struct ApplicationLoadingView: View {
  let state: ApplicationLoadState
  let stage: ApplicationLoadStage
  let cancel: () -> Void
  let retry: () -> Void

  var body: some View {
    ScrollView {
      VStack(spacing: ReadingStyle.groupGap) {
        switch state {
        case .failed:
          PageState(
            failure: Text("Unable to load accounts"),
            description: Text("Your saved data has been kept. Unlock the device and try again."),
            retry: RetryAction(identifier: "retry-startup", perform: retry))
        case .cancelled:
          ContentUnavailableView {
            Label("Loading stopped.", systemImage: "pause.circle")
          } description: {
            Text("Your saved data has been kept. Continue when you’re ready.")
          } actions: {
            Button("Continue", action: retry).failureRetryStyle()
              .accessibilityIdentifier("continue-startup")
          }
        case .cancelling:
          PageState(loading: Text("Stopping…"))
          Text("Finishing the current storage step to keep your saved data safe.")
            .foregroundStyle(.secondary)
        case .loading, .ready:
          switch stage {
          case .database: PageState(loading: Text("Opening saved data…"))
          case .accounts: PageState(loading: Text("Loading accounts…"))
          case .preferences: PageState(loading: Text("Loading preferences…"))
          }
          Text("This may take longer after an update.").foregroundStyle(.secondary)
          // The page's other action, as a page state's actions are: large bordered.
          Button("Stop loading", action: cancel).failureRetryStyle()
            .accessibilityIdentifier("cancel-startup")
        }
      }
      .multilineTextAlignment(.center)
      .frame(maxWidth: .infinity)
      .padding(.vertical, ReadingStyle.pageInset).readingColumn()
    }
    .defaultScrollAnchor(.center)
    .accessibilityIdentifier("application-startup")
  }
}
