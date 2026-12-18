#if canImport(UIKit)
  import RoostApplication
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostPlatform
  import SwiftUI

  extension ReadingShell {
    /// Drafts made from new shares open in the drafts list unless something else is showing.
    func importShares() async {
      guard scenePhase == .active else { return }
      let chatAvailable = await features.reading.chat.refreshAvailability()
      guard scenePhase == .active, navigation.account == account, !Task.isCancelled
      else { return }
      guard
        let report = await features.importShares(
          into: account, includeMessages: chatAvailable)
      else { return }
      guard scenePhase == .active, navigation.account == account, !Task.isCancelled
      else { return }
      let notice =
        report.discarded > 0 || (report.kept > 0 && !router.mentionedWaitingShares) ? report : nil
      let idle = readingUncovered
      // What came from the share sheet shows over the tabs, as an opening request does.
      if idle, !report.messages.isEmpty || !report.imported.isEmpty || notice != nil {
        navigation.dismissDrawer()
      }
      if !report.messages.isEmpty {
        var newlyStaged: [PendingSharedMessage] = []
        for message in report.messages {
          if features.reading.chat.stageSharedMessage(message, owner: account) {
            newlyStaged.append(message)
          }
        }
        if idle, let latest = newlyStaged.last {
          if let conversationID = latest.conversationID {
            navigation.open(.route(.conversation(conversationID)))
          } else {
            navigation.open(.route(.messages))
          }
        }
      }
      if !report.imported.isEmpty, let list = router.browsingDrafts {
        router.waitingShareNotice = notice ?? router.waitingShareNotice
        await list.load()
      } else if !report.imported.isEmpty, idle {
        router.waitingShareNotice = notice
        showDrafts()
      } else if idle, router.browsingDrafts == nil {
        router.shareNotice = notice
      } else {
        return
      }
      if notice != nil, report.kept > 0 { router.mentionedWaitingShares = true }
    }
    var keyboardTarget: ReadingKeyboardClaim? {
      guard scenePhase == .active, readingUncovered, !navigation.drawerPresented else { return nil }
      return keyboard.current(
        owner: account, tab: navigation.selectedTab,
        depth: navigation.stack(navigation.selectedTab).path.count)
    }
    /// A single stable host survives pushes, pops and tab switches. Native text input keeps
    /// first-responder priority; no page independently registers these letter commands.
    var readingKeyboardCommands: some View {
      Group {
        Button("Next post") { keyboardTarget?.model?.moveFocus(by: 1) }
          .keyboardShortcut("j", modifiers: [])
        Button("Previous post") { keyboardTarget?.model?.moveFocus(by: -1) }
          .keyboardShortcut("k", modifiers: [])
        Button("Open post") {
          guard let target = keyboardTarget, let route = target.model?.focusedRoute else { return }
          if case .post = route, let post = target.likePost, post.id != nil {
            let mediaAllowed = post.mediaAccess(
              settings: features.settings.sensitiveMedia.settings(for: account), revealed: false
            ).isAllowed
            features.reading.postDetailPreheat.preheat(
              post, images: features.reading.images,
              environment: features.reading.network.environment,
              mediaAllowed: mediaAllowed, scale: displayScale)
          }
          let tab = navigation.selectedTab
          let path = navigation.stack(tab)
          guard path.path.last != route else { return }
          path.path.append(route)
        }
        .keyboardShortcut("o", modifiers: [])
        .disabled(keyboardTarget?.model?.focusedRoute == nil)
        Button(keyboardLikeTitle) {
          guard let post = keyboardTarget?.likePost, features.actions.interactions.available else {
            return
          }
          features.actions.interactions.requestToggle(
            .like, of: post, confirmation: actionConfirmation,
            required: features.settings.preferences.confirmLike)
        }
        .keyboardShortcut("l", modifiers: [])
        .disabled(keyboardTarget?.likePost == nil || !features.actions.interactions.available)
        Button("Refresh") {
          Task {
            guard let model = keyboardTarget?.model else { return }
            await model.refresh()
          }
        }.keyboardShortcut("r", modifiers: .command)
      }
      .disabled(keyboardTarget == nil)
      .frame(width: 0, height: 0).opacity(0)
    }
    var keyboardLikeTitle: LocalizedStringKey {
      if let post = keyboardTarget?.likePost, features.actions.interactions.isOn(.like, of: post) {
        return "Unlike"
      }
      return "Like"
    }
    /// A shortcut or another app's request closes the account drawer and goes ahead.
    func acceptOpeningRequest() {
      guard scenePhase == .active, readingUncovered, navigation.account == account,
        let action = openingRequests?.take(for: account)
      else { return }
      navigation.dismissDrawer()
      switch action {
      case .compose(let text): openNewPost(text: text)
      case .tab(let tab): navigation.open(.tab(tab))
      }
    }
    /// `composeButton`: the tab whose New post button was tapped, so the editor grows out of it.
    func openNewPost(text: String = "", from composeButton: AppTab? = nil) {
      guard readingUncovered, scenePhase == .active, navigation.account == account else { return }
      router.composing = ComposerPresentation(
        model: ComposerModel(
          owner: account, draft: Draft(owner: account.id, target: .newPost, text: text),
          drafts: features.drafts.store, attachments: features.drafts.attachments,
          publishing: publishing, mentionSource: features.reading.reader,
          typeaheadSource: features.reading.typeahead,
          gifSource: features.reading.gifs,
          communitySource: features.publishing.community, communityReader: features.reading.reader,
          threadMediaPolicy: features.availability.threadMediaPolicy,
          uploads: features.availability.uploads),
        composeButton: composeButton)
    }
    var composeCommands: some View {
      Button("New post") { openNewPost() }
        .keyboardShortcut("n", modifiers: .command)
        .disabled(
          !readingUncovered || scenePhase != .active || navigation.account != account
            || navigation.drawerPresented
        )
        .frame(width: 0, height: 0).opacity(0)
    }
    var tabCommands: some View {
      Group {
        ForEach(effectiveTabs.prefix(9).enumerated(), id: \.element) { index, tab in
          // As choosing the tab does: the shown tab goes back to its root, then to the top.
          Button(title(tab)) { navigation.reselect(tab) }
            .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
        }
      }
      .disabled(router.managingAccounts || challenge != nil || navigation.drawerPresented)
      .frame(width: 0, height: 0).opacity(0)
    }
    /// The coordinator new posts go through, where this account can post at all.
    var publishing: PublishCoordinator? {
      features.availability.canPublish ? features.publishing.coordinator : nil
    }
    /// Waits while account management is open, so the two sheets never compete.
    var challenge: ChallengePresentation? {
      router.managingAccounts ? nil : features.reading.challenges.presentation(for: account)
    }
    var readingUncovered: Bool {
      Self.isUncovered(
        router: router, actionConfirmation: actionConfirmation,
        challenges: features.reading.challenges, browser: browser, account: account)
    }
    static func isUncovered(
      router: ShellRouter, actionConfirmation: ActionConfirmation,
      challenges: ChallengeCenter, browser: ReadingBrowser, account: AccountRef
    ) -> Bool {
      let challengePending =
        !router.managingAccounts && challenges.presentation(for: account) != nil
      return router.isUncovered(
        actionConfirmationPending: actionConfirmation.pending != nil,
        challengePending: challengePending,
        browserActive: browser.request != nil)
    }
  }
#endif
