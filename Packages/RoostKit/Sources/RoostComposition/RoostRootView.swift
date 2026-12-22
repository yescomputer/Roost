#if canImport(UIKit)
  import RoostApplication
  public import RoostUI
  import Foundation
  public import SwiftUI
  public import RoostDomain
  import RoostIdentity
  import RoostPlatform
  import RoostMedia
  import UIKit

  public struct RoostRootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.readingDiagnostics.appOpeningRequests) private var openingRequests
    @Environment(\.openURL) private var systemOpenURL
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    private let model: ApplicationModel
    private let postWindow: PostWindowRoute?
    private let isPostWindow: Bool
    @State private var navigation = SceneNavigation()
    @State private var sceneID = UUID()
    @State private var openedPostWindow: PostWindowBinding?
    @State private var deferredIncomingURLs: [URL] = []
    @State private var managingAccounts = false
    @State private var directLogin: LoginPresentation? = nil
    @State private var directLoginError: String? = nil
    @State private var launchAppearance = LaunchAppearance.read()
    public init(model: ApplicationModel) {
      self.model = model
      postWindow = nil
      isPostWindow = false
    }
    public init(model: ApplicationModel, postWindow: PostWindowRoute?) {
      self.model = model
      self.postWindow = postWindow
      isPostWindow = true
    }
    private var selectedAccount: AccountSessionSnapshot? {
      guard let snapshot = model.service?.current else { return nil }
      if isPostWindow {
        guard case .ready(let reference) = PostWindowAdmission.resolve(postWindow, in: snapshot)
        else { return nil }
        return snapshot.accounts.first { $0.reference == reference }
      }
      return snapshot.accounts.first {
        $0.id == snapshot.activeAccount && $0.status != .signingOut
      }
    }
    private var postWindowReady: Bool {
      guard let postWindow, let account = selectedAccount?.reference else { return false }
      return openedPostWindow == PostWindowBinding(route: postWindow, account: account)
    }

    @ViewBuilder private var postWindowStatus: some View {
      switch PostWindowAdmission.resolve(postWindow, in: model.service?.current) {
      case .loading:
        PageState(loading: Text("Loading accounts…"))
      case .unavailable:
        PageState(
          empty: Text("Post window unavailable"), systemImage: "rectangle.badge.exclamationmark",
          description: Text(
            "The original account is unavailable. Reopen the post from an account you choose.")
        )
        .accessibilityIdentifier("post-window-unavailable")
      case .ready:
        PageState(loading: Text("Loading…"))
      }
    }

    private var takesOpeningRequests: Bool {
      !isPostWindow && openingRequests?.takesRequests(in: sceneID) == true
    }
    private func bringMainWindowForwardIfNeeded() {
      guard !isPostWindow, scenePhase == .active else { return }
      openingRequests?.bringForward(mainWindow: sceneID)
    }
    private struct MainWindowNeed: Equatable {
      let request: UUID?
      let mainWindowOpen: Bool
      let active: Bool
    }
    /// A shortcut can bring a post window to the front, which never takes the request; it shows
    /// the main window that was active last, or opens one when none is open. When none is open
    /// yet, a short wait lets a main window that is still connecting, as on a cold launch with
    /// restored windows, take the request first.
    private func showMainWindowIfNeeded() async {
      guard isPostWindow, supportsMultipleWindows, scenePhase == .active,
        openingRequests?.pending != nil
      else { return }
      if openingRequests?.mainWindows.isEmpty == true {
        do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
      }
      switch openingRequests?.claimMainWindow() {
      case .open: openWindow(id: AppOpeningRequests.mainWindowID)
      case .show(let show): show()
      case nil: break
      }
    }

    public var body: some View {
      accountPresentations(rootContent)
        .onChange(of: shownAppearance) { _, shown in
          guard let shown, shown != launchAppearance else { return }
          launchAppearance = shown
          shown.write()
        }
    }

    /// The chosen appearance and accent, or until the preferences are read, the ones the app
    /// showed last (`LaunchAppearance`).
    private var appearance: AppAppearance {
      model.preferences?.appearance ?? launchAppearance.appearance
    }
    private var shownAppearance: LaunchAppearance? {
      model.preferences.map { LaunchAppearance(appearance: $0.appearance, accent: $0.accentColor) }
    }
    private var accent: AccentChoice { model.preferences?.accentColor ?? launchAppearance.accent }
    private struct WindowLook: Equatable {
      let appearance: AppAppearance
      let accent: AccentChoice
      let account: AccountRef?
    }

    private var rootContent: some View {
      Group {
        if let service = model.service, model.state == .ready {
          if isPostWindow, !postWindowReady || model.reading == nil {
            postWindowStatus
          } else if let reading = model.reading, let account = selectedAccount {
            if let scope = reading.scope(ifPresentFor: account.reference) {
              ReadingShell(
                account: account.reference, service: service, features: scope,
                navigation: navigation, synthetic: model.usesSyntheticLogin,
                managingAccounts: $managingAccounts,
                sessionRecovery: isPostWindow
                  ? nil : sessionRecoveryPrompt(for: account, service: service)
              )
              .id(account.reference)
            } else {
              PageState(loading: Text("Loading…"))
            }
          } else {
            makeAccountManagementView(service: service)
          }
        } else {
          ApplicationLoadingView(
            state: model.state, stage: model.loadStage,
            cancel: model.cancelStartup,
            retry: { Task { await model.start(retry: true) } })
        }
      }
      .preferredColorScheme(appearance.colorScheme)
      .tint(accent.color)
      .readingTypography(model.preferences?.textSize ?? .standard)
      .environment(
        \.readingDisplay,
        ReadingDisplayScope(
          imageQuality: model.preferences?.imageQuality.mediaPreference ?? .auto,
          density: model.preferences?.readingDensity ?? .comfortable,
          lineHeight: model.preferences?.lineHeight ?? .standard,
          accent: accent.color,
          link: accent.linkColor(on: appearance),
          pageBackground: appearance.pageBackground,
          groupedSurface: appearance.groupedSurface,
          mediaSize: model.preferences?.mediaSize ?? .standard)
      )
      .transformEnvironment(\.readingDiagnostics) {
        $0.metricArchive = model.metricArchive
        $0.diagnosticExporter = model.diagnosticExporter
        // Only the main window that became active last sees opening requests; post windows and
        // other main windows never take one.
        $0.appOpeningRequests = takesOpeningRequests ? openingRequests : nil
      }
      .modifier(RootObservationModifier(model: model))
      .task { await model.start() }
      // A new appearance, accent or account crossfades the window instead of cutting to it.
      .background {
        WindowCrossfade(
          trigger: WindowLook(
            appearance: appearance, accent: accent, account: selectedAccount?.reference)
        )
        .frame(width: 0, height: 0)
      }
      .background {
        if !isPostWindow {
          SceneSessionReader { session in
            openingRequests?.register(mainWindow: sceneID) {
              UIApplication.shared.activateSceneSession(
                for: UISceneSessionActivationRequest(session: session))
            }
          }
          .frame(width: 0, height: 0)
        }
      }
      .onAppear { bringMainWindowForwardIfNeeded() }
      .task(
        id: MainWindowNeed(
          request: isPostWindow ? openingRequests?.pending?.id : nil,
          mainWindowOpen: openingRequests?.mainWindows.isEmpty == false,
          active: scenePhase == .active)
      ) { await showMainWindowIfNeeded() }
      .onChange(of: scenePhase) {
        bringMainWindowForwardIfNeeded()
        if scenePhase == .background {
          Task { _ = await model.reading?.flushMediaAccesses() }
        } else if scenePhase == .active {
          model.schedulePostReadyMaintenanceIfNeeded()
          Task { await model.service?.retryUnavailableSessions() }
        }
      }
      // A session the keychain withheld before the first unlock is read again once it can be.
      .onReceive(
        NotificationCenter.default.publisher(
          for: UIApplication.protectedDataDidBecomeAvailableNotification)
      ) { _ in
        Task { await model.service?.retryUnavailableSessions() }
      }
      .onChange(of: model.pendingRoute, initial: true) {
        drainPendingIncomingRoutes()
      }
      .onChange(of: model.reading != nil, initial: true) {
        drainPendingIncomingRoutes()
      }
      .onDisappear {
        if !isPostWindow { openingRequests?.remove(mainWindow: sceneID) }
        if isPostWindow, let service = model.service {
          let id = sceneID
          Task { await service.unregisterWindowAccount(sceneID: id) }
        }
      }
      // Per-scene navigation and window admission bind here; process-wide account synchronization
      // is owned solely by ApplicationModel so multiple windows never duplicate maintenance sweeps.
      .task(
        id: ReadingSync(
          revision: model.service?.current?.revision,
          reading: model.reading.map(ObjectIdentifier.init), postWindow: postWindow)
      ) {
        if model.service?.current != nil {
          let reference = selectedAccount?.reference
          if isPostWindow, let service = model.service {
            if let reference {
              await service.registerWindowAccount(reference.id, sceneID: sceneID)
            } else {
              await service.unregisterWindowAccount(sceneID: sceneID)
            }
          }
          let boundReference = selectedAccount?.reference
          if let reading = model.reading, let boundReference {
            _ = reading.scope(for: boundReference)
          }
          navigation.bind(boundReference)
          if !isPostWindow { openingRequests?.bind(boundReference) }
          if isPostWindow, let postWindow, let boundReference {
            let binding = PostWindowBinding(route: postWindow, account: boundReference)
            if openedPostWindow != binding {
              navigation.open(.route(.post(postWindow.post)))
              openedPostWindow = binding
            }
          } else {
            openedPostWindow = nil
          }
        }
      }
      .onOpenURL { url in
        guard !isPostWindow || selectedAccount != nil else { return }
        if model.reading == nil {
          deferredIncomingURLs.append(url)
        } else {
          openIncomingURL(url)
        }
      }
      .environment(
        \.openURL,
        OpenURLAction { url in
          let resolution = LinkResolver.resolve(url)
          if let fallback = unavailableWebFallback(for: resolution, originalURL: url) {
            if fallback == url { return .systemAction }
            systemOpenURL(fallback)
            return .handled
          }
          switch resolution {
          case .externalWeb: return .systemAction
          case .unsupported: return .discarded
          default:
            guard !isPostWindow || selectedAccount != nil else { return .discarded }
            navigation.open(resolution, inPlace: true)
            return .handled
          }
        }
      )
    }

    private func accountPresentations<Content: View>(_ content: Content) -> some View {
      content
        .sheet(isPresented: $managingAccounts) {
          if let service = model.service {
            let activeReading = selectedAccount.flatMap {
              model.reading?.scope(ifPresentFor: $0.reference)?.reading
            }
            makeAccountManagementView(service: service, reading: activeReading)
          }
        }
        .sheet(item: $directLogin) { presentation in
          if let service = model.service {
            LoginSheet(presentation: presentation) {
              presentation.stop()
              Task {
                await service.endLogin(presentation.lease)
                beginDirectLogin(service: service, target: presentation.lease.target)
              }
            }
          }
        }
        .alert(
          "Account change failed",
          isPresented: Binding(
            get: { directLoginError != nil }, set: { if !$0 { directLoginError = nil } })
        ) {
          Button("OK", role: .cancel) {}
        } message: {
          Text(directLoginError ?? String(localized: "Please try again."))
        }
    }

    private func sessionRecoveryPrompt(
      for account: AccountSessionSnapshot, service: AccountService
    ) -> SessionRecoveryPrompt? {
      guard account.status == .recoverableInvalidSession else { return nil }
      let locked = account.diagnostic == .credentialUnavailable
      let canSignIn = !locked && account.diagnostic != .cleanupFailed
      let title =
        locked
        ? String(localized: "Unlock your device to continue")
        : String(localized: "Sign in again to continue")
      let reason =
        locked
        ? String(localized: "Roost restores this sign-in after the device unlocks.")
        : AccountSessionCopy.status(for: account, restoreFailures: service.restoreFailures)
          ?? String(localized: "This account needs attention")
      return SessionRecoveryPrompt(
        title: title,
        reason: reason,
        isKeychainLocked: locked,
        canSignIn: canSignIn,
        isBusy: service.isMutating,
        signInAgain: { beginDirectLogin(service: service, target: account.id) },
        manageAccounts: { managingAccounts = true },
        retryUnlock: { Task { await service.retryUnavailableSessions() } })
    }

    private func beginDirectLogin(service: AccountService, target: AccountID?) {
      let label: String? = {
        guard let target, let accounts = service.current?.accounts,
          let account = accounts.first(where: { $0.id == target })
        else { return nil }
        return AccountSessionCopy.distinguishingName(account, among: accounts, profiles: [:])
      }()
      Task {
        do {
          let lease = try await service.beginLogin(target: target)
          directLogin = RootObservationModifier.makeLoginPresentation(
            model: model, service: service, lease: lease, targetLabel: label)
        } catch AccountServiceError.busy {
          directLoginError = String(
            localized: "Another account change is being saved. Please try again.")
        } catch {
          directLoginError = String(
            localized: "The account could not be changed. Your saved data has been kept.")
        }
      }
    }

    private func drainPendingIncomingRoutes() {
      guard model.reading != nil else { return }
      if !isPostWindow, let url = model.takePendingRoute() {
        openIncomingURL(url)
      }
      guard !deferredIncomingURLs.isEmpty else { return }
      let queued = deferredIncomingURLs
      deferredIncomingURLs.removeAll()
      for url in queued {
        openIncomingURL(url)
      }
    }

    private func openIncomingURL(_ url: URL) {
      let resolution = LinkResolver.resolve(url)
      if let fallback = unavailableWebFallback(for: resolution, originalURL: url) {
        systemOpenURL(fallback)
        return
      }
      navigation.open(resolution)
    }

    private func unavailableWebFallback(
      for resolution: LinkResolution, originalURL: URL
    ) -> URL? {
      let canUseChat = model.reading?.availability.canUseChat ?? false
      let canListenSpaces =
        (model.reading?.availability.canListenSpaces ?? false)
        && (model.reading?.reading.audioSpaces.isAvailable ?? false)
      return UnavailableRouteFallback.webURL(
        for: resolution, originalURL: originalURL,
        canUseChat: canUseChat, canListenSpaces: canListenSpaces)
    }

    private func makeAccountManagementView(
      service: AccountService, reading: ReadingServices? = nil
    ) -> AccountManagementView {
      RootObservationModifier.accountManagementView(
        model: model, service: service, reading: reading)
    }
  }

  private struct RootObservationModifier: ViewModifier {
    let model: ApplicationModel
    #if DEBUG
      func body(content: Content) -> some View {
        content.transformEnvironment(\.readingDiagnostics) {
          $0.debugProbeSink = model.debugProbeSink
        }
      }

      static func accountManagementView(
        model: ApplicationModel, service: AccountService, reading: ReadingServices?
      ) -> AccountManagementView {
        AccountManagementView(
          service: service, synthetic: model.usesSyntheticLogin, reading: reading,
          debugLogin: model.debugLogin)
      }

      static func makeLoginPresentation(
        model: ApplicationModel, service: AccountService, lease: LoginLease,
        targetLabel: String? = nil
      ) -> LoginPresentation {
        LoginPresentation(
          lease: lease, service: service, synthetic: model.usesSyntheticLogin,
          targetLabel: targetLabel, debugLogin: model.debugLogin)
      }
    #else
      func body(content: Content) -> some View { content }

      static func accountManagementView(
        model: ApplicationModel, service: AccountService, reading: ReadingServices?
      ) -> AccountManagementView {
        AccountManagementView(
          service: service, synthetic: model.usesSyntheticLogin, reading: reading)
      }

      static func makeLoginPresentation(
        model: ApplicationModel, service: AccountService, lease: LoginLease,
        targetLabel: String? = nil
      ) -> LoginPresentation {
        LoginPresentation(
          lease: lease, service: service, synthetic: model.usesSyntheticLogin,
          targetLabel: targetLabel)
      }
    #endif
  }

  private struct PostWindowBinding: Equatable {
    let route: PostWindowRoute
    let account: AccountRef
  }

  /// What the reading environment was last brought up to date with.
  private struct ReadingSync: Hashable {
    let revision: UInt64?
    let reading: ObjectIdentifier?
    let postWindow: PostWindowRoute?
  }

  struct AccountManagementView: View {
    let service: AccountService
    let synthetic: Bool
    let reading: ReadingServices?
    @State private var profiles: [AccountID: UserRecord] = [:]
    @State private var login: LoginPresentation? = nil
    @State private var removing: AccountSessionSnapshot? = nil
    /// The account whose sign-in was just renewed here; its row says so while the panel is open.
    @State private var renewed: AccountID? = nil
    /// The confirmation names the account as its row does, so a second account can't be
    /// removed by mistake, even when neither has a username or a picture.
    private var removalTitle: Text {
      guard let removing, let accounts = service.current?.accounts else {
        return Text("Remove this account?")
      }
      if let username = username(removing) { return Text("Remove @\(username) from this device?") }
      return Text("Remove \(distinguishingName(removing, among: accounts)) from this device?")
    }
    private func username(_ account: AccountSessionSnapshot) -> String? {
      profiles[account.id]?.username ?? account.registration.username
    }
    private func displayName(_ account: AccountSessionSnapshot) -> String? {
      profiles[account.id]?.name ?? account.registration.displayName
    }
    /// What tells this account apart from the others: its username, else a display name no
    /// other account shares, else the end of its account number on this device.
    private func distinguishingName(
      _ account: AccountSessionSnapshot, among accounts: [AccountSessionSnapshot]
    ) -> String {
      AccountSessionCopy.distinguishingName(account, among: accounts, profiles: profiles)
    }
    /// The row's second line names the account when it has no username to show.
    private func fallbackLine(
      _ account: AccountSessionSnapshot, among accounts: [AccountSessionSnapshot]
    ) -> String? {
      guard username(account) == nil else { return nil }
      let name = distinguishingName(account, among: accounts)
      return name == displayName(account) ? nil : name
    }
    @State private var errorMessage: String? = nil
    @Environment(\.isPresented) private var isPresented
    @Environment(\.dismiss) private var dismiss
    #if DEBUG
      let debugLogin: CompositionDebugLoginConfiguration
      init(
        service: AccountService, synthetic: Bool, reading: ReadingServices? = nil,
        debugLogin: CompositionDebugLoginConfiguration = CompositionDebugLoginConfiguration()
      ) {
        self.service = service
        self.synthetic = synthetic
        self.reading = reading
        self.debugLogin = debugLogin
      }
      private func makeLoginPresentation(
        lease: LoginLease, targetLabel: String?
      ) -> LoginPresentation {
        LoginPresentation(
          lease: lease, service: service, synthetic: synthetic, targetLabel: targetLabel,
          debugLogin: debugLogin)
      }
    #else
      init(
        service: AccountService, synthetic: Bool, reading: ReadingServices? = nil
      ) {
        self.service = service
        self.synthetic = synthetic
        self.reading = reading
      }
      private func makeLoginPresentation(
        lease: LoginLease, targetLabel: String?
      ) -> LoginPresentation {
        LoginPresentation(
          lease: lease, service: service, synthetic: synthetic, targetLabel: targetLabel)
      }
    #endif

    var body: some View {
      NavigationStack {
        Group {
          if let snapshot = service.current, !snapshot.accounts.isEmpty {
            ReadingList {
              if synthetic {
                Section {
                  Label("Local UI test session", systemImage: "testtube.2").font(.footnote)
                    .foregroundStyle(.secondary)
                }
              }
              if let active = snapshot.accounts.first(where: {
                $0.id == snapshot.activeAccount && $0.status == .recoverableInvalidSession
              }) {
                Section {
                  recoveryCard(active, among: snapshot.accounts)
                }
              }
              Section {
                ForEach(snapshot.accounts) { account in
                  HStack {
                    Button {
                      // Choosing another account closes the panel on its Home; a failure keeps
                      // the panel open behind its alert.
                      let switching = snapshot.activeAccount != account.id
                      Task {
                        let selected = await perform { try await service.select(account.id) }
                        if selected, switching, isPresented { dismiss() }
                      }
                    } label: {
                      HStack(spacing: ReadingStyle.columnSpacing) {
                        AccountPanelAvatar(
                          owner: account.reference,
                          url: profiles[account.id]?.avatarURL, reading: reading,
                          current: snapshot.activeAccount == account.id)
                        VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
                          Text(
                            profiles[account.id]?.name ?? account.registration.displayName
                              ?? account.registration.username ?? String(localized: "Account")
                          )
                          .font(ReadingStyle.name)
                          if let username = username(account) {
                            Text("@\(username)").font(ReadingStyle.metadata).foregroundStyle(
                              .secondary)
                          } else if let line = fallbackLine(account, among: snapshot.accounts) {
                            Text(line).font(ReadingStyle.metadata).foregroundStyle(.secondary)
                              .accessibilityIdentifier("account-fallback-name-\(account.id.userID)")
                          }
                          if let status = status(account) {
                            Text(status).font(.footnote).foregroundStyle(.secondary)
                          } else if renewed == account.id {
                            StatusRow(tone: .success, Text("Signed in again"))
                              .font(.footnote).foregroundStyle(.secondary)
                              .accessibilityIdentifier("account-signed-in-again")
                          }
                        }
                        // A button centres wrapped lines; a long name stays in line with its status.
                        .multilineTextAlignment(.leading)
                        Spacer()
                        if snapshot.activeAccount == account.id {
                          Image(systemName: "checkmark").foregroundStyle(.tint)
                        }
                      }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(.primary)
                    .accessibilityAddTraits(snapshot.activeAccount == account.id ? .isSelected : [])
                    .accessibilityIdentifier("select-account-\(account.id.userID)")
                    ReadingMenu {
                      Button("Sign in again") { beginLogin(target: account.id) }
                      Button("Remove from this device", role: .destructive) { removing = account }
                    } label: {
                      Image(systemName: "ellipsis").minimumTapTarget()
                    }
                    .accessibilityIdentifier("account-actions-\(account.id.userID)")
                  }
                  .disabled(service.isMutating)
                }
              }
              if service.hasPendingCleanup {
                Section {
                  StatusRow(
                    tone: .unknown,
                    Text("Some local cleanup is pending. Roost will retry when it next opens."))
                }
              }
            }
            .accessibilityIdentifier("accounts-list")
          } else {
            // The same brand header as About, and the one action that moves this page forward.
            VStack(spacing: BrandHeader.actionSpacing) {
              BrandHeader()
              Button("Sign in with X") { beginLogin() }
                .emptyStateAction()
                .disabled(service.isMutating)
                .accessibilityIdentifier("add-account-empty")
            }
            .padding(ReadingStyle.pageInset).frame(maxWidth: .infinity, maxHeight: .infinity)
          }
        }
        .navigationTitle(isPresented ? Text("Accounts") : Text(""))
        .navigationBarTitleDisplayMode(.inline)
        .presentationDetents([.medium, .large])
        .toolbar {
          if let snapshot = service.current, !snapshot.accounts.isEmpty {
            ToolbarItem(placement: .topBarTrailing) {
              Button("Add account", systemImage: "person.badge.plus") { beginLogin() }
                .disabled(service.isMutating)
                .accessibilityIdentifier("add-account")
            }
          }
          // Opened over the reading tabs, the sheet offers an explicit way back, apart from
          // Add account rather than in one glass with it.
          if isPresented {
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            ToolbarItem(placement: .confirmationAction) {
              doneButton.disabled(service.isMutating).accessibilityIdentifier("accounts-done")
            }
          }
        }
        .task(id: service.current?.revision) {
          guard let reading, let accounts = service.current?.accounts else { return }
          var saved = profiles
          for account in accounts {
            if let profile = try? await reading.reader.cachedProfile(owner: account.reference) {
              saved[account.id] = profile
            }
          }
          guard !Task.isCancelled else { return }
          let current = Set(service.current?.accounts.map(\.id) ?? [])
          profiles = saved.filter { current.contains($0.key) }
        }
        .sheet(item: $login) { presentation in
          LoginSheet(presentation: presentation) {
            presentation.stop()
            Task {
              await service.endLogin(presentation.lease)
              beginLogin(target: presentation.lease.target)
            }
          }
          .onChange(of: presentation.saved) { _, saved in
            if saved { renewed = presentation.lease.target }
          }
        }
        .alert(
          removalTitle,
          isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
          presenting: removing
        ) { account in
          Button("Remove from this device", role: .destructive) {
            Task { await perform { try await service.remove(account.id) } }
          }
        } message: { account in
          if service.current?.activeAccount == account.id {
            Text(
              "This is the account you're using now. This removes its saved session, drafts, attachments, history, settings, local filters and caches from this device. Other sessions on X are not affected."
            )
          } else {
            Text(
              "This removes this account’s saved session, drafts, attachments, history, settings, local filters and caches from this device. Other sessions on X are not affected."
            )
          }
        }
        .alert(
          "Account change failed",
          isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
        ) {
          Button("OK", role: .cancel) {}
        } message: {
          Text(errorMessage ?? String(localized: "Please try again."))
        }
      }
    }

    /// Shown at the top of the accounts panel when the current account's saved session cannot be
    /// used, naming the reason and offering direct recovery without hiding the account list.
    private func recoveryCard(
      _ account: AccountSessionSnapshot, among accounts: [AccountSessionSnapshot]
    ) -> some View {
      let locked = account.diagnostic == .credentialUnavailable
      let canSignIn = !locked && account.diagnostic != .cleanupFailed
      return VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
        HStack(spacing: ReadingStyle.columnSpacing) {
          AccountPanelAvatar(
            owner: account.reference, url: profiles[account.id]?.avatarURL, reading: reading)
          VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
            Text(locked ? "Unlock your device to continue" : "Sign in again to continue")
              .font(.headline)
            Text(
              username(account).map { "@\($0)" }
                ?? distinguishingName(account, among: accounts)
            )
            .font(ReadingStyle.metadata).foregroundStyle(.secondary)
          }
        }
        VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
          if locked {
            Text("Roost restores this sign-in after the device unlocks.")
          } else {
            Text(status(account) ?? String(localized: "This account needs attention"))
            Text("Drafts, history and settings on this device are kept.")
          }
        }
        .font(.footnote).foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("account-recovery-reason")
        if locked {
          Button("Retry") { Task { await service.retryUnavailableSessions() } }
            .failureRetryStyle()
            .accessibilityIdentifier("account-recovery-retry")
        } else if canSignIn {
          Button("Sign in again") { beginLogin(target: account.id) }
            .primaryConfirmation()
            .accessibilityIdentifier("account-recovery-sign-in")
        }
      }
      .disabled(service.isMutating)
      .padding(.vertical, 4)
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("account-recovery-card")
    }

    /// The sheet finishes with the system confirm button; a tinted text button there does not keep
    /// enough contrast in the dark appearance.
    private var doneButton: some View { ModalDoneButton { dismiss() } }
    private func beginLogin(target: AccountID? = nil) {
      renewed = nil
      let label: String? = {
        guard let target, let accounts = service.current?.accounts,
          let account = accounts.first(where: { $0.id == target })
        else { return nil }
        return distinguishingName(account, among: accounts)
      }()
      Task {
        await perform {
          let lease = try await service.beginLogin(target: target)
          login = makeLoginPresentation(lease: lease, targetLabel: label)
        }
      }
    }

    /// Whether the change was saved; a failure says why in the panel's alert.
    @discardableResult
    private func perform(_ action: () async throws -> Void) async -> Bool {
      do {
        try await action()
        return true
      } catch AccountServiceError.busy {
        errorMessage = String(localized: "Another account change is being saved. Please try again.")
      } catch {
        errorMessage = String(
          localized: "The account could not be changed. Your saved data has been kept.")
      }
      return false
    }

    private func status(_ account: AccountSessionSnapshot) -> String? {
      AccountSessionCopy.status(for: account, restoreFailures: service.restoreFailures)
    }
  }

  private enum AccountSessionCopy {
    static func distinguishingName(
      _ account: AccountSessionSnapshot, among accounts: [AccountSessionSnapshot],
      profiles: [AccountID: UserRecord]
    ) -> String {
      if let username = profiles[account.id]?.username ?? account.registration.username {
        return "@" + username
      }
      let displayName: (AccountSessionSnapshot) -> String? = {
        profiles[$0.id]?.name ?? $0.registration.displayName
      }
      if let name = displayName(account),
        accounts.filter({ displayName($0) == name }).count == 1
      {
        return name
      }
      // Four digits, or as many more as it takes to differ from the other accounts.
      let others = accounts.filter { $0.id != account.id }.map(\.id.userID)
      let id = account.id.userID
      let length =
        (4..<max(4, id.count)).first { length in
          !others.contains { $0.hasSuffix(id.suffix(length)) }
        } ?? id.count
      return String(localized: "Account ending in \(String(id.suffix(length)))")
    }

    static func status(
      for account: AccountSessionSnapshot, restoreFailures: [AccountID: SessionRestoreFailure]
    ) -> String? {
      switch account.status {
      case .ready: nil
      case .initializing: String(localized: "Preparing account…")
      case .recoverableInvalidSession:
        switch account.diagnostic {
        case .credentialUnavailable: String(localized: "Unlock your device to continue")
        case .corruptCredential: restoreProblem(restoreFailures[account.id])
        default: String(localized: "This account needs attention")
        }
      case .signingOut: String(localized: "Removing account…")
      }
    }

    /// Names what stopped the saved session, so an expired sign-in reads differently from storage
    /// this device no longer holds.
    static func restoreProblem(_ failure: SessionRestoreFailure?) -> String {
      switch failure {
      case .vaultMissing:
        String(localized: "This device no longer has this account's sign-in. Sign in again.")
      case .vaultCorrupt, .vaultVersionMismatch, .payloadUnreadable, .payloadMismatch:
        String(localized: "The saved sign-in is damaged. Sign in again.")
      case .authTokenExpired, .csrfTokenExpired:
        String(localized: "The sign-in has expired. Sign in again.")
      case .signInCookiesMissing:
        String(localized: "The saved sign-in is incomplete. Sign in again.")
      case .keychainUnavailable: String(localized: "Unlock your device to continue")
      case nil: String(localized: "This account needs attention")
      }
    }
  }

  /// Reports the window scene's session once the view joins a window, so another window can
  /// bring this one to the front.
  private struct SceneSessionReader: UIViewRepresentable {
    let found: @MainActor (UISceneSession) -> Void
    func makeUIView(context: Context) -> ReaderView { ReaderView(found: found) }
    func updateUIView(_ view: ReaderView, context: Context) { view.found = found }

    final class ReaderView: UIView {
      var found: @MainActor (UISceneSession) -> Void
      init(found: @escaping @MainActor (UISceneSession) -> Void) {
        self.found = found
        super.init(frame: .zero)
        isUserInteractionEnabled = false
      }
      required init?(coder: NSCoder) { return nil }
      override func didMoveToWindow() {
        super.didMoveToWindow()
        if let session = window?.windowScene?.session { found(session) }
      }
    }
  }
#endif
