#if canImport(UIKit)
  import RoostApplication
  import RoostUI
  import RoostAppleBridges
  import Foundation
  import Observation
  import RoostCredentials
  import RoostDomain
  import RoostIdentity
  import RoostPlatform
  import SwiftUI

  @MainActor @Observable
  final class LoginPresentation: Identifiable {
    let lease: LoginLease
    let service: AccountService
    let synthetic: Bool
    let targetLabel: String?
    let controller: WebLoginController?
    let webState: WebLoginViewState
    var saving = false
    var saved = false
    var errorMessage: String?
    var canRetry = false
    var id: UUID { lease.contextID }
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    #if DEBUG
      let debugLogin: CompositionDebugLoginConfiguration

      init(
        lease: LoginLease, service: AccountService, synthetic: Bool,
        targetLabel: String? = nil,
        debugLogin: CompositionDebugLoginConfiguration = CompositionDebugLoginConfiguration()
      ) {
        self.lease = lease
        self.service = service
        self.synthetic = synthetic
        self.targetLabel = targetLabel
        self.debugLogin = debugLogin
        let controller: WebLoginController? =
          synthetic
          ? debugLogin.localLoginController?(lease.contextID)
          : WebLoginController(contextID: lease.contextID)
        self.controller = controller
        self.webState = controller?.state ?? WebLoginViewState()
        if !synthetic {
          controller?.onCandidate = { [weak self] candidate in self?.save(candidate) }
        }
      }

      func signInSynthetic(_ id: String) {
        guard synthetic, controller == nil,
          let candidate = debugLogin.localLoginCandidate
        else { return }
        do {
          save(try candidate(id))
        } catch { errorMessage = String(localized: "The synthetic sign-in could not be prepared.") }
      }
    #else
      init(
        lease: LoginLease, service: AccountService, synthetic: Bool,
        targetLabel: String? = nil
      ) {
        self.lease = lease
        self.service = service
        self.synthetic = synthetic
        self.targetLabel = targetLabel
        let controller = synthetic ? nil : WebLoginController(contextID: lease.contextID)
        self.controller = controller
        self.webState = controller?.state ?? WebLoginViewState()
        if !synthetic {
          controller?.onCandidate = { [weak self] candidate in self?.save(candidate) }
        }
      }
    #endif

    func save(_ candidate: WebLoginCandidate) {
      guard !saving else { return }
      saving = true
      errorMessage = nil
      canRetry = false
      saveTask = Task { @MainActor [weak self] in
        guard let self else { return }
        do {
          try await service.completeLogin(candidate, lease: lease)
          saved = true
          webState.phase = .completed
        } catch AccountServiceError.reloadRequired {
          errorMessage = String(
            localized: "The account was saved. Reopen Roost to finish loading it.")
        } catch SessionError.invalidIdentity {
          canRetry = true
          if let targetLabel {
            errorMessage = String(
              localized:
                "You signed in to a different account. Sign in with \(targetLabel) and try again.")
          } else {
            errorMessage = String(
              localized:
                "You signed in to a different account. Sign in with the account you are recovering and try again."
            )
          }
        } catch is SessionError {
          errorMessage = String(
            localized: "This sign-in is no longer current. Close it and try again.")
        } catch {
          canRetry = true
          errorMessage = String(
            localized: "The account could not be saved. Existing account data has been kept.")
        }
        saving = false
      }
    }

    func stop() { controller?.stop() }
  }

  private struct LoginWebView: UIViewControllerRepresentable {
    let controller: WebLoginController
    func makeUIViewController(context: Context) -> WebLoginController { controller }
    func updateUIViewController(_ uiViewController: WebLoginController, context: Context) {}
    static func dismantleUIViewController(_ uiViewController: WebLoginController, coordinator: ()) {
      uiViewController.stop()
    }
  }

  struct LoginSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let presentation: LoginPresentation
    var retry: () -> Void = {}
    @State private var confirmingReload = false

    var body: some View {
      NavigationStack {
        Group {
          if presentation.saving {
            PageState(loading: Text("Saving account…")).accessibilityIdentifier("login-saving")
          } else if let error = presentation.errorMessage {
            PageState(
              failure: Text("Unable to save account"), description: Text(verbatim: error),
              retry: presentation.canRetry
                ? RetryAction(identifier: "login-retry", perform: retry) : nil)
          } else {
            loginContent
          }
        }
        .navigationTitle(presentation.lease.target == nil ? "Add account" : "Sign in again")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            ModalCloseButton {
              presentation.stop()
              dismiss()
            }
            .disabled(presentation.saving || presentation.service.isMutating)
            .accessibilityIdentifier("login-cancel")
          }
        }
      }
      // The sign-in page scrolls; a pull past its top must not end the isolated session.
      // Cancel stays available to leave on purpose.
      .interactiveDismissDisabled(true)
      .onChange(of: presentation.saved) { _, saved in if saved { dismiss() } }
      .onDisappear {
        presentation.stop()
        Task { await presentation.service.endLogin(presentation.lease) }
      }
    }

    @ViewBuilder
    private var loginContent: some View {
      #if DEBUG
        if presentation.synthetic, presentation.controller == nil {
          VStack(spacing: ReadingStyle.groupGap) {
            Text("Synthetic sign-in").font(.headline)
            Text("Local UI test data. No request is sent to X.").foregroundStyle(.secondary)
            ForEach(presentation.debugLogin.localLoginAccountIDs, id: \.self) { id in
              Button("Use test account \(id)") { presentation.signInSynthetic(id) }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("synthetic-sign-in-\(id)")
            }
          }.padding(ReadingStyle.pageInset)
        } else {
          browserContent
        }
      #else
        browserContent
      #endif
    }

    @ViewBuilder private var browserContent: some View {
      if presentation.webState.failure == .tls {
        WebTLSFailureView(host: presentation.webState.host)
      } else {
        ZStack {
          if let controller = presentation.controller {
            LoginWebView(controller: controller)
            if presentation.webState.isLanding {
              PageState(loading: Text("Saving account…"))
                .background(.background)
                .accessibilityIdentifier("login-landing-saving")
            }
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The page's host, the account and any notice sit over the web page as status bars.
        .pageStatusBars(edge: .top) {
          VStack(spacing: 0) {
            // The host is what a person checks before typing a password: the label colour, not
            // the quiet one other status bars take.
            PageStatusBar(
              systemImage: "lock.shield",
              Text(verbatim: hostLine).foregroundStyle(.primary).fontWeight(.medium)
            ) {
              if presentation.webState.isLoading || presentation.webState.isRendering {
                ProgressView().controlSize(.small)
              }
              PageStatusBarButton("Reload page", identifier: "login-reload") {
                confirmingReload = true
              }
            }
            .lineLimit(1)
            if presentation.webState.isStalled {
              PageStatusBar(
                tone: .unknown,
                Text("If the sign-in page stays empty or shows an error, reload it.")
              )
              .accessibilityIdentifier("login-stalled")
            }
            if presentation.webState.notice == .passkeyUnavailable {
              PageStatusBar(
                systemImage: "key.slash",
                Text(
                  "Passkeys aren’t available in the embedded sign-in window. Use your password or a verification code instead."
                )
              ) {
                NoticeDismissButton(identifier: "login-passkey-dismiss") {
                  presentation.webState.notice = nil
                }
                .padding(.vertical, -PageStatusBarMetrics.verticalPadding)
              }
              .accessibilityIdentifier("login-passkey-notice")
            }
            if let failure = presentation.webState.failure {
              PageStatusBar(tone: .failure, Text(message(for: failure))) {
                if presentation.webState.canRetry {
                  PageStatusBarButton("Retry", identifier: "login-inline-retry") {
                    presentation.controller?.retry()
                  }
                }
              }
            }
          }
          .animation(
            ReadingStyle.motion(reduced: reduceMotion),
            value: [
              presentation.webState.notice == .passkeyUnavailable,
              presentation.webState.failure != nil,
              presentation.webState.isStalled,
            ])
        }
        // Reloading is the person's own choice: it never happens on a timer, and nothing they
        // typed is sent again.
        .alert("Reload the sign-in page?", isPresented: $confirmingReload) {
          Button("Reload page") { presentation.controller?.retry() }
          Button("Cancel", role: .cancel) {}
        } message: {
          Text("Sign-in starts over, and what you've typed on the page is cleared.")
        }
      }
    }

    /// The sign-in page's host, then the account being signed in again.
    private var hostLine: String {
      guard presentation.lease.target != nil, let target = presentation.targetLabel else {
        return presentation.webState.host
      }
      return "\(presentation.webState.host) · \(target)"
    }

    private func message(for failure: WebLoginFailure) -> LocalizedStringKey {
      switch failure {
      case .tls: "The secure connection could not be verified. Roost cannot continue to this page."
      case .identityUnavailable:
        "The account could not be identified yet. Wait for sign-in to finish or try again."
      case .connection: "The sign-in page could not be loaded. Check your connection and try again."
      case .webProcess: "The sign-in page closed unexpectedly. You can retry."
      case .unsupportedNavigation: "This link cannot be opened in the sign-in window."
      }
    }
  }
#endif
