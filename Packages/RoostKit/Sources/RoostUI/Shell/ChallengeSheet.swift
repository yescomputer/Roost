#if canImport(UIKit)
  import RoostAppleBridges
  import RoostApplication
  import Foundation
  import Observation
  import RoostDomain
  import RoostPlatform
  import SwiftUI

  @MainActor @Observable
  final class ChallengeSession {
    let presentation: ChallengePresentation
    let controller: ChallengeWebController
    private(set) var saving = false

    init?(presentation: ChallengePresentation, center: ChallengeCenter, service: AccountService) {
      guard let context = service.webContext(for: presentation.account),
        let profile = service.browserProfile(for: presentation.account)
      else { return nil }
      self.presentation = presentation
      controller = ChallengeWebController(
        contextID: context, page: presentation.page, profile: profile)
      controller.onCleared = { [weak self, weak center, weak service] cookies in
        guard let self, let center, let service, !self.saving else { return }
        self.saving = true
        Task { await center.clear(presentation, cookies: cookies, service: service) }
      }
    }
  }

  private struct ChallengeWebView: UIViewControllerRepresentable {
    let controller: ChallengeWebController
    func makeUIViewController(context: Context) -> ChallengeWebController { controller }
    func updateUIViewController(_ uiViewController: ChallengeWebController, context: Context) {}
    static func dismantleUIViewController(
      _ uiViewController: ChallengeWebController, coordinator: ()
    ) {
      uiViewController.stop()
    }
  }

  struct ChallengeSheet: View {
    let presentation: ChallengePresentation
    let center: ChallengeCenter
    let service: AccountService
    @State private var session: ChallengeSession?
    @State private var prepared = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
      NavigationStack {
        Group {
          if let session {
            content(session)
          } else if prepared {
            PageState(
              empty: Text("Verification unavailable"), systemImage: "checkmark.shield",
              description: Text("This account’s browser session is not available on this device."))
          } else {
            PageState(loading: Text("Loading…"))
          }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          if let session, session.controller.state.failure != .tls {
            ToolbarItem(placement: .topBarTrailing) {
              Button("Retry", systemImage: "arrow.clockwise") { session.controller.reload() }
                .labelStyle(.iconOnly)
                .disabled(!session.controller.state.canRetry || session.saving)
                .secondaryToolbarTool()
                .accessibilityIdentifier("challenge-retry")
            }
          }
          ToolbarItem(placement: .cancellationAction) {
            ModalCloseButton { center.cancel(presentation) }
              .disabled(session?.saving == true)
              .accessibilityIdentifier("challenge-cancel")
          }
        }
      }
      // A pull past the top of the verification page must not drop it; Cancel leaves.
      .interactiveDismissDisabled(true)
      .task(id: presentation.id) {
        if let context = service.webContext(for: presentation.account) {
          await WebSessionCookieBridge.sync(
            owner: presentation.account, contextID: context, service: service)
        }
        guard !Task.isCancelled else { return }
        session = ChallengeSession(presentation: presentation, center: center, service: service)
        prepared = true
      }
      .onDisappear { session?.controller.stop() }
      .accessibilityIdentifier("challenge-sheet")
    }

    private var title: Text {
      if session?.controller.state.confirmsAccount == true || presentation.confirmsAccount {
        Text("Account confirmation")
      } else {
        Text("Verification")
      }
    }

    @ViewBuilder private func content(_ session: ChallengeSession) -> some View {
      let state = session.controller.state
      if state.failure == .tls {
        WebTLSFailureView(host: state.host)
      } else {
        // The page's host and what X asks for sit over the web page as status bars.
        ChallengeWebView(controller: session.controller)
          .pageStatusBars(edge: .top) {
            VStack(spacing: 0) {
              PageStatusBar(systemImage: "checkmark.shield", Text(verbatim: state.host)) {
                if state.phase == .loading || session.saving { ProgressView().controlSize(.small) }
              }
              .lineLimit(1)
              Group {
                if state.confirmsAccount {
                  Text(
                    "X requires account confirmation. Complete the steps below to return to Home; Roost will then try once more."
                  )
                } else {
                  Text(
                    "X needs to confirm this browser before Roost can continue. Nothing is retried until you finish or cancel."
                  )
                }
              }
              .font(.footnote).foregroundStyle(.secondary)
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(.bottom, PageStatusBarMetrics.verticalPadding).readingColumn()
              if let failure = state.failure {
                // Retry sits with the failure it answers, as well as in the navigation bar.
                PageStatusBar(tone: .failure, Text(message(failure))) {
                  if state.canRetry {
                    PageStatusBarButton("Retry", identifier: "challenge-inline-retry") {
                      session.controller.reload()
                    }
                    .disabled(session.saving)
                  }
                }
              }
            }
            .animation(ReadingStyle.motion(reduced: reduceMotion), value: state.failure != nil)
          }
      }
    }

    private func message(_ failure: ChallengePageFailure) -> LocalizedStringKey {
      switch failure {
      case .tls: "The secure connection could not be verified. Roost cannot continue to this page."
      case .connection: "The verification page could not be loaded. Check your connection."
      case .webProcess: "The verification page closed unexpectedly. You can retry."
      case .unsupportedNavigation: "This link cannot be opened in the verification window."
      }
    }
  }
#endif
