#if canImport(UIKit)
  import RoostAppleBridges
  import RoostDomain
  import RoostIdentity
  import RoostPlatform
  import SwiftUI

  private struct ReportPostWebView: UIViewControllerRepresentable {
    let controller: ReportPostWebController
    func makeUIViewController(context: Context) -> ReportPostWebController { controller }
    func updateUIViewController(_ controller: ReportPostWebController, context: Context) {}
    static func dismantleUIViewController(_ controller: ReportPostWebController, coordinator: ()) {
      controller.stop()
    }
  }
  struct PostReportPresentation { let open: (PostManagementTarget) -> Void }

  struct PostReportSheet: View {
    let target: PostManagementTarget
    let service: AccountService
    let preparation: any PostReportPreparing
    @Environment(\.dismiss) private var dismiss
    @Environment(\.readingAccount.composerAccount) private var accountIdentity
    @State private var controller: ReportPostWebController?
    @State private var request: SessionRequest?
    @State private var failed = false
    @State private var attempt = 0
    private struct PrepareKey: Equatable {
      let target: PostManagementTarget
      let attempt: Int
    }
    private var active: Bool {
      service.current?.isAccountVisible(target.owner.id) == true
        && service.current?.accounts.contains(where: { $0.reference == target.owner }) == true
    }
    private var accountName: String {
      let identity = accountIdentity?.owner == target.owner ? accountIdentity : nil
      let registration = service.current?.accounts.first { $0.reference == target.owner }?
        .registration
      let username = [identity?.username, registration?.username].compactMap { $0 }
        .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
      if let username { return "@" + username }
      return [identity?.name, registration?.displayName].compactMap { $0 }
        .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        ?? target.owner.id.userID
    }
    var body: some View {
      NavigationStack {
        Group {
          if let controller {
            // The page's own state covers it instead of pushing it down.
            ReportPostWebView(controller: controller)
              .overlay {
                ZStack {
                  if controller.state.failed {
                    PageState(
                      failure: Text("The official report page could not be loaded."), retry: retry
                    )
                    .background(.background)
                    .accessibilityIdentifier("post-report-failed")
                  } else if controller.state.loading {
                    ProgressView().loadingReveal()
                  }
                }
                .pageStateFade([controller.state.failed, controller.state.loading])
              }
          } else if failed {
            PageState(
              failure: Text("Report unavailable"),
              description: Text(
                "The post or this account’s browser session could not be confirmed."),
              retry: retry)
          } else {
            PageState()
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .pageStateFade([controller == nil, failed])
        // How to report stays over the page as X's own page scrolls under it.
        .pageStatusBars(edge: .top) {
          PageStatusBar(
            systemImage: "flag",
            Text(
              "Open the post menu on X and choose Report. X handles the form and confirms any submission."
            ))
        }
        .navigationTitle("Report on X").navigationBarTitleDisplayMode(.inline)
        // The account that reports, under the title, as other sheets name their state.
        .navigationSubtitle(Text("Reporting with \(accountName)"))
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            ModalCloseButton {
              stop()
              dismiss()
            }.accessibilityIdentifier("post-report-close")
          }
        }
      }
      // Once X's form shows, a pull past its top must not drop what was filled in; the close
      // button leaves on purpose.
      .interactiveDismissDisabled(controller != nil)
      .task(id: PrepareKey(target: target, attempt: attempt)) { await prepare() }
      .onChange(of: active) {
        if !active {
          stop()
          dismiss()
        }
      }
      .onDisappear { stop() }
      .accessibilityIdentifier("post-report-sheet")
    }
    private var retry: RetryAction {
      RetryAction(identifier: "post-report-retry") {
        stop()
        failed = false
        attempt += 1
      }
    }
    private func prepare() async {
      guard active else {
        failed = true
        return
      }
      do {
        let page = try await preparation.prepare(target)
        try Task.checkCancellation()
        guard page.target == target, active else { throw PostManagementError.unconfirmed }
        let lease = try await service.beginRequest(owner: target.owner, scope: .page)
        request = lease
        try await service.validateRequest(lease)
        guard active, let context = service.webContext(for: target.owner),
          let profile = service.browserProfile(for: target.owner), !Task.isCancelled
        else { throw PostManagementError.unavailable }
        await WebSessionCookieBridge.sync(
          owner: target.owner, contextID: context, service: service)
        guard active, !Task.isCancelled else { throw PostManagementError.unavailable }
        controller = ReportPostWebController(page: page, contextID: context, profile: profile) {
          guard active else { return false }
          do {
            try await service.validateRequest(lease)
            return active
          } catch { return false }
        }
      } catch {
        stop()
        failed = true
      }
    }
    private func stop() {
      controller?.stop()
      controller = nil
      if let lease = request {
        request = nil
        Task { await service.finishRequest(lease) }
      }
    }
  }
#else
  import RoostDomain
  import SwiftUI
  struct PostReportPresentation { let open: (PostManagementTarget) -> Void }
#endif
