import RoostUI
import SwiftUI

/// What shows while the app opens its saved data. A quick launch never shows it: the page
/// fades in only after `appearDelay`, and Stop loading only after `stopDelay`, so a launch
/// that is merely slow does not flash a spinner and a button. A failure or a stop shows at once.
struct ApplicationLoadingView: View {
  static let appearDelay: Duration = ReadingStyle.loadingDelay * 2
  static let stopDelay: Duration = .milliseconds(2500)
  let state: ApplicationLoadState
  let stage: ApplicationLoadStage
  let cancel: () -> Void
  let retry: () -> Void
  @Environment(\.readingDisplay.pageBackground) private var pageBackground
  @State private var shown = false
  @State private var stoppable = false

  private var loading: Bool {
    switch state {
    case .loading, .ready: true
    case .failed, .cancelled, .cancelling: false
    }
  }

  var body: some View {
    content
      .opacity(shown || !loading ? 1 : 0)
      .animation(ReadingStyle.fade, value: shown)
      .animation(ReadingStyle.fade, value: stoppable)
      .animation(ReadingStyle.fade, value: stage)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background { if let pageBackground { pageBackground.ignoresSafeArea() } }
      .task {
        do { try await Task.sleep(for: Self.appearDelay) } catch { return }
        shown = true
        do { try await Task.sleep(for: Self.stopDelay - Self.appearDelay) } catch { return }
        stoppable = true
      }
  }

  private var content: some View {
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
            .opacity(stoppable ? 1 : 0).disabled(!stoppable)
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
