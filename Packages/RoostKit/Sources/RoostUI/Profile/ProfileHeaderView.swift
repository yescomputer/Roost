import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostText
import SwiftUI

/// The top of a profile page. Counts appear only when the account's data states them.
struct ProfileHeaderView: View {
  private struct AboutTarget: Hashable {
    let owner: AccountRef
    let user: UserIdentity
    let username: String
  }
  let user: UserRowModel
  let images: any ImageLoading
  let environment: MediaEnvironment
  let owner: AccountRef
  @Environment(\.readingServices) private var readingServices
  @Environment(\.socialActions) private var socialActions
  @Environment(\.displayScale) private var scale
  @Environment(\.dynamicTypeSize) private var dynamicType
  @Environment(\.verticalSizeClass) private var verticalSizeClass
  @Environment(\.timelinePageVisible) private var active
  @Environment(\.openRoute) private var openRoute
  @State private var editing = false
  @State private var showingAbout = false
  @State private var confirmingAction: UserAction?
  private var confirmation: ActionConfirmation? { readingServices.actionConfirmation }
  private var preferences: PreferencesModel? { readingServices.preferences }
  private var chatModel: ChatModel? { readingServices.chatModel }
  private var follows: FollowModel? { socialActions.follows }
  private var actions: UserActionModel? { socialActions.userActions }
  private var profileEditor: (any OwnProfileEditing)? { socialActions.profileEditor }
  private var relations: ProfileRelationsModel? { socialActions.profileRelations }
  private var details: (any ProfileDetailsReading)? { socialActions.profileDetails }
  private var listMembership: ListMembershipPresentation? {
    socialActions.listMembershipPresentation
  }
  var body: some View {
    let bannerResource = user.bannerURL.flatMap { try? ImageVariantResolver.resolve($0) }
    let hasBanner = bannerResource != nil
    VStack(alignment: .leading, spacing: 8) {
      if let resource = bannerResource {
        GeometryReader { geometry in
          RemoteImage(
            request: ImageRequest(
              resource: resource, access: .account(owner), environment: environment,
              maximumDimension: ImageRequest.displayDimension(geometry.size.width * scale)),
            loader: images,
            contentMode: .fill
          ).frame(width: geometry.size.width, height: geometry.size.height).clipped()
        }
        .frame(height: 200)
        .padding(.horizontal, -ReadingStyle.pageInset)
      }
      if wideAndShort {
        // A landscape phone has little height: the name and the main action sit beside the
        // picture, so the first screen ends with them in view above the tab bar.
        HStack(alignment: .center, spacing: 12) {
          avatar
          VStack(alignment: .leading, spacing: 4) {
            identity
            profileActions
          }
          if !dynamicType.isAccessibilitySize {
            Spacer(minLength: 8)
            statistics
          }
        }
        .padding(.top, hasBanner ? -40 : 0)
      } else if dynamicType.isAccessibilitySize {
        avatar.padding(.top, hasBanner ? -40 : 0)
        identity
        profileActions
      } else {
        // As on X, the actions end the avatar's row instead of taking a row of their own.
        HStack(alignment: .bottom, spacing: 8) {
          avatar
          Spacer(minLength: 8)
          avatarRowActions
        }
        .padding(.top, hasBanner ? -40 : 0)
        identity
      }
      if let bio = user.bio, !bio.isEmpty {
        ProfileBioText(bio: bio).equatable()
      }
      if hasFacts { profileFacts }
      if dynamicType.isAccessibilitySize {
        statistics
      } else if !wideAndShort {
        inlineStatistics
      }
      if user.id.userID != owner.id.userID {
        ProfileFollowingContextView(owner: owner, user: user.id).id(target)
      }
      if !user.available {
        Label("This account is unavailable", systemImage: "person.crop.circle.badge.xmark")
          .foregroundStyle(.secondary)
      }
      actionStatus
      // Only a write the person made reports back here; the preference read stays quiet.
      if let relations, let result = relations.results[target], result.outcome != .confirmed(.ack) {
        let retry =
          result.outcome == .unknown
          ? RetryAction(
            disabled: relations.busy.contains(target), identifier: "profile-reposts-retry"
          ) { Task { await relations.refresh(target) } } : nil
        Group {
          if !result.dispatched {
            StatusRow(tone: .failure, Text("Preference was not sent."), retry: retry)
          } else if case .refused(let codes) = result.outcome {
            let reason = codes.map(String.init).joined(separator: ", ")
            StatusRow(
              tone: .failure, Text("X refused the preference change (\(reason))."), retry: retry)
          } else if result.outcome == .unknown {
            StatusRow(
              tone: .unknown,
              Text("Repost preference could not be confirmed. Check before trying again."),
              retry: retry)
          }
        }.accessibilityIdentifier("profile-reposts-status")
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .contain).accessibilityIdentifier("profile-header")
    .task(
      id: ProfileReadActivation(
        revision: relations?.revision ?? 0, active: active, followed: user.followed)
    ) {
      await relations?.refreshIfNeeded(target, followed: user.followed, active: active)
    }
    .task(id: active ? target : nil) {
      if active { actions?.refreshIfNeeded(user: user, owner: owner) }
    }
    .onChange(of: user.followed) {
      if let known = relations?.values[target]?.value.following, let following = user.followed,
        known != following
      {
        relations?.relationshipChanged(target)
      }
    }
    .onChange(of: target) {
      editing = false
      showingAbout = false
      confirmingAction = nil
    }
    .alert(
      actionTitle,
      isPresented: Binding(
        get: { confirmingAction != nil }, set: { if !$0 { confirmingAction = nil } }),
      presenting: confirmingAction
    ) { action in
      if let actions {
        // Blocking ends any follow relationship and unblocking does not restore it, so both ask.
        Button(actionButtonTitle(action), role: action == .block ? .destructive : nil) {
          actions.change(action, user: user, owner: owner)
          confirmingAction = nil
        }
      }
      Button("Cancel", role: .cancel) { confirmingAction = nil }
    } message: { action in
      Text(verbatim: actionMessage(action))
    }
    .sheet(isPresented: $showingAbout) {
      if let details, let username = user.username {
        AccountAboutView(target: user.id, username: username, owner: owner, source: details)
          .id(AboutTarget(owner: owner, user: user.id, username: username.lowercased()))
      }
    }
  }

  private var hasFacts: Bool {
    user.location?.isEmpty == false || !user.workExperience.isEmpty || user.website != nil
      || user.joinedAt != nil || user.protected == true
  }

  /// Location, work, joined date, protection and website flow along one line and wrap as
  /// needed, as on X, instead of taking a line each.
  private var profileFacts: some View {
    FlowLayout(spacing: 12, lineSpacing: 4) {
      if let location = user.location, !location.isEmpty {
        // The symbol's own spoken name ("remove map pin" in Chinese) misdescribes it; the
        // item reads as one element that says what the text is.
        Label {
          Text(verbatim: location).lineLimit(1)
        } icon: {
          Image(systemName: "mappin.and.ellipse").accessibilityLabel(Text("Location"))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Location: \(location)"))
        .accessibilityIdentifier("profile-location")
      }
      ForEach(user.workExperience.enumerated(), id: \.offset) { _, experience in
        Label {
          VStack(alignment: .leading, spacing: 1) {
            if let title = experience.title {
              Text(verbatim: "\(title) · \(experience.companyName)")
            } else {
              Text(verbatim: experience.companyName)
            }
            if let range = experience.dateRangeText {
              Text(verbatim: range).font(.caption2).foregroundStyle(.tertiary)
            }
          }
        } icon: {
          Image(systemName: "briefcase")
        }
        .accessibilityIdentifier("profile-work-experience")
      }
      if let website = user.website {
        // The target hangs above and below the line, so the line keeps the text's height.
        Link(destination: website) {
          Label(ProfileWebsite.displayText(website), systemImage: "link").lineLimit(1)
            .frame(minHeight: ReadingStyle.minimumTap).contentShape(Rectangle())
        }
        .foregroundStyle(.tint).padding(.vertical, dynamicType.isAccessibilitySize ? 0 : -13)
        .accessibilityIdentifier("profile-website")
      }
      if let joined = user.joinedAt {
        Label {
          Text("Joined \(ReadingDateFormat.monthAndYear(joined))")
        } icon: {
          Image(systemName: "calendar")
        }
      }
      if user.protected == true { Label("Protected account", systemImage: "lock") }
    }
    .font(ReadingStyle.metadata).foregroundStyle(.secondary)
  }

  /// "300 Following  50K Followers  1.2K Posts" as on X. The counts keep 44 pt targets that
  /// hang above and below the line.
  private var inlineStatistics: some View {
    HStack(spacing: 16) {
      if let following = user.following {
        RelationshipCount(value: following, user: user.id, directory: .following, inline: true)
      }
      if let followers = user.followers {
        RelationshipCount(value: followers, user: user.id, directory: .followers, inline: true)
      }
      if let posts = user.posts {
        ProfileCount(value: posts, label: ProfileCount.postsLabel(posts), inline: true)
      }
    }
    .padding(.vertical, -12)
  }

  private var statistics: some View {
    let layout =
      dynamicType.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
      : AnyLayout(HStackLayout(spacing: 12))
    return layout {
      if let posts = user.posts {
        ProfileCount(value: posts, label: ProfileCount.postsLabel(posts))
      }
      if let following = user.following {
        RelationshipCount(value: following, user: user.id, directory: .following)
      }
      if let followers = user.followers {
        RelationshipCount(value: followers, user: user.id, directory: .followers)
      }
    }
  }

  private var wideAndShort: Bool { verticalSizeClass == .compact }
  private var avatar: some View {
    ReadingAvatar(
      url: user.avatar, owner: owner, images: images, environment: environment,
      diameter: ReadingStyle.profileAvatar
    )
    .background(.background, in: Circle()).padding(3)
    .background(.background, in: Circle())
  }
  private var identity: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(user.name).font(.headline).accessibilityIdentifier("profile-name")
      if let username = user.username {
        Text("@\(username)").font(.callout).foregroundStyle(.secondary)
      }
    }
  }

  /// The actions at the trailing end of the avatar's row.
  private var avatarRowActions: some View {
    HStack(spacing: 8) { actionControls(trailing: true) }
      .controlSize(.regular).buttonBorderShape(.capsule)
  }

  /// One row of capsules as tall as Follow's: text labels and icons sit on the same line of body
  /// text, so the bordered styles draw equal heights at every text size. Each control's 44 pt
  /// target grows around its capsule without changing it; the capsules keep the row's leading
  /// edge, so a narrow one leaves the same gap as the others.
  private var profileActions: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 8) { actionControls() }
      VStack(alignment: .leading, spacing: 0) { actionControls() }
    }
    .controlSize(.regular).buttonBorderShape(.capsule)
  }

  /// A symbol drawn as text keeps the line's height; a bare image is only as tall as its glyph,
  /// which made the envelope and the ellipsis buttons shorter than Follow.
  private func lineIcon(_ title: LocalizedStringKey, systemImage: String) -> some View {
    Label {
      Text(title)
    } icon: {
      Text(Image(systemName: systemImage))
    }
    .labelStyle(.iconOnly)
  }

  /// The leading row reads Follow first; on the avatar's row the main action sits at the
  /// trailing edge, as on X.
  @ViewBuilder private func actionControls(trailing: Bool = false) -> some View {
    let edge: Alignment = trailing ? .trailing : .leading
    if trailing {
      moreControl(edge)
      messageControl(edge)
      editControl(edge)
      followButton.minimumTapTarget(alignment: edge)
    } else {
      followButton.minimumTapTarget(alignment: edge)
      messageControl(edge)
      editControl(edge)
      moreControl(edge)
    }
  }

  @ViewBuilder private func messageControl(_ edge: Alignment) -> some View {
    if user.id.userID != owner.id.userID, user.available,
      let chatModel, chatModel.isAvailable, let openRoute
    {
      Button {
        Task {
          if let conversation = await chatModel.openDirectConversation(with: user.id) {
            openRoute.open(.conversation(conversation.id))
          }
        }
      } label: {
        lineIcon("Message", systemImage: "envelope")
      }
      .buttonStyle(.bordered).minimumTapTarget(alignment: edge)
      .accessibilityIdentifier("profile-message")
    }
  }

  @ViewBuilder private func editControl(_ edge: Alignment) -> some View {
    if user.id.userID == owner.id.userID, user.available,
      let username = user.username, let profileEditor
    {
      // Editing is the reader's own tool, not a call to action: a plain bordered button.
      Button("Edit profile") { editing = true }
        .buttonStyle(.bordered).minimumTapTarget(alignment: edge)
        .accessibilityIdentifier("profile-edit")
        .sheet(isPresented: $editing) {
          ProfileEditorView(
            owner: owner, username: username, editor: profileEditor, images: images,
            environment: environment
          ).id(owner)
        }
    }
  }

  @ViewBuilder private func moreControl(_ edge: Alignment) -> some View {
    if hasMoreActions {
      // Groups are split by dividers: a menu section would drop its items' identifiers.
      Menu {
        if details != nil, user.username != nil {
          Button("About this account", systemImage: "info.circle") { showingAbout = true }
            .accessibilityIdentifier("profile-about-open")
          Divider()
        }
        if user.available, user.id.userID != owner.id.userID, openRoute != nil {
          listActions
          Divider()
        }
        if user.available {
          ProfileCopyActions(user: user)
        }
        if actions?.available == true, user.id.userID != owner.id.userID {
          Divider()
          userActions
            .disabled(actionPending || follows?.isPending(user, owner: owner) == true)
        }
      } label: {
        // A menu takes taps only inside its own frame, so the 44 pt target is the label and the
        // capsule within it is a system bordered button shown for its look, not tapped.
        Button {
        } label: {
          lineIcon("More", systemImage: "ellipsis")
        }
        .buttonStyle(.bordered).allowsHitTesting(false).accessibilityHidden(true)
        .minimumTapTarget(alignment: edge)
      }
      .buttonStyle(.plain).accessibilityLabel(Text("More"))
      .accessibilityIdentifier("profile-more-actions")
    }
  }

  private var hasMoreActions: Bool {
    user.available || (details != nil && user.username != nil)
      || (actions?.available == true && user.id.userID != owner.id.userID)
  }

  private var actionTitle: Text {
    switch confirmingAction {
    case .unblock?: Text("Unblock this account?")
    default: Text("Block this account?")
    }
  }
  private func actionButtonTitle(_ action: UserAction) -> LocalizedStringKey {
    switch action {
    case .mute: "Mute"
    case .block: "Block"
    case .unmute: "Unmute"
    case .unblock: "Unblock"
    }
  }
  private func actionMessage(_ action: UserAction) -> String {
    let identity = user.name + (user.username.map { "\n@" + $0 } ?? "")
    let explanation =
      switch action {
      case .block:
        String(
          localized:
            "Blocking also removes any follow relationship. Unblocking does not restore it.")
      case .unblock: String(localized: "Unblocking does not restore any follow relationship.")
      case .unmute, .mute: ""
      }
    return identity + "\n\n" + explanation
  }

  private var followButton: some View { ProfileFollowButton(user: user, owner: owner) }

  private var target: FollowTarget { FollowTarget(owner: owner, user: user.id) }
  private var actionPending: Bool { actions?.pending.contains(target) == true }
  private var actionUncertain: Bool { actions?.uncertain.contains(target) == true }

  @ViewBuilder private var userActions: some View {
    if let actions, actions.available, user.id.userID != owner.id.userID {
      Group {
        if let relations {
          if relations.canChange(target, followed: user.followed),
            let enabled = relations.values[target]?.value.wantRetweets
          {
            Button(
              enabled ? "Turn off reposts" : "Turn on reposts", systemImage: "arrow.2.squarepath"
            ) {
              Task { await relations.change(!enabled, target: target, followed: user.followed) }
            }.accessibilityIdentifier("profile-reposts-toggle")
          }
        }
        if !actionUncertain {
          if let muted = user.muted {
            if muted {
              // A mute is undone from the same menu, so neither direction asks first.
              Button("Unmute", systemImage: "speaker.wave.2") {
                actions.change(.unmute, user: user, owner: owner)
              }
            } else {
              Button("Mute", systemImage: "speaker.slash") {
                actions.change(.mute, user: user, owner: owner)
              }
            }
          }
          if let blocked = user.blocked {
            if blocked {
              Button("Unblock", systemImage: "hand.raised.slash") { confirmingAction = .unblock }
            } else {
              Button("Block", systemImage: "hand.raised", role: .destructive) {
                confirmingAction = .block
              }
            }
          }
        }
      }
    }
  }

  /// Another account's lists: the account's own lists it is on, the lists it made or follows,
  /// and the lists it is on.
  @ViewBuilder private var listActions: some View {
    if user.available, user.id.userID != owner.id.userID, let openRoute {
      Group {
        if let listMembership {
          Button {
            listMembership.open(user)
          } label: {
            Label("Add or remove from lists", systemImage: "text.badge.plus")
          }
          .accessibilityIdentifier("profile-add-to-lists")
        }
        Button {
          openRoute.open(.userLists(user.id, .combined))
        } label: {
          Label("Lists they created or follow", systemImage: "list.bullet")
        }
        .accessibilityIdentifier("profile-view-lists")
        Button {
          openRoute.open(.userLists(user.id, .memberships))
        } label: {
          Label("Lists that include this account", systemImage: "person.crop.rectangle.stack")
        }
        .accessibilityIdentifier("profile-list-memberships")
      }
    }
  }

  @ViewBuilder private var actionStatus: some View {
    if user.id.userID != owner.id.userID {
      if actionPending { StatusRow(working: Text("Checking account status…")) }
      let retry =
        actions.map { actions in
          actions.available && actions.needsRefresh(user: user, owner: owner)
            ? RetryAction(disabled: actionPending, identifier: "profile-relationship-retry") {
              actions.refresh(user: user, owner: owner)
            } : nil
        } ?? nil
      if actionUncertain {
        StatusRow(
          tone: .unknown,
          Text("Couldn't confirm the change. Check account status before trying again."),
          retry: retry)
      } else if let retry {
        Button(action: retry.perform) {
          Text(retry.title).minimumTapTarget(alignment: .leading)
        }
        .disabled(retry.disabled).accessibilityIdentifier("profile-relationship-retry")
      }
      if actions?.unsaved.contains(target) == true {
        StatusRow(
          tone: .failure, Text("Status confirmed on X, but couldn't be saved for offline use."))
      }
      if user.muted == true { Label("Muted", systemImage: "speaker.slash") }
      if user.blocked == true { Label("Blocked", systemImage: "hand.raised") }
    }
  }

  private var unfollowTitle: Text {
    if let username = user.username { Text("Unfollow @\(username)?") } else { Text("Unfollow?") }
  }
}

/// Renders the bio's links and mentions only when the bio text changes, not on every update of
/// the header around it.
private struct ProfileBioText: View, Equatable {
  let bio: String

  var body: some View {
    Text(
      TextRenderer.render(
        TextDocument(rawText: bio, textRevision: "profile-bio", indexUnit: .utf16)
      ).attributedString()
    ).font(.body).readingLineSpacing(bio, size: 17).textSelection(.enabled)
  }
}

/// A website as X shows it: the host without "www." and the path, never the scheme.
nonisolated enum ProfileWebsite {
  static func displayText(_ url: URL) -> String {
    guard var host = url.host(percentEncoded: false), !host.isEmpty else {
      return url.absoluteString
    }
    if host.lowercased().hasPrefix("www.") { host.removeFirst(4) }
    var path = url.path(percentEncoded: false)
    if path.hasSuffix("/") { path.removeLast() }
    return host + path
  }
}
