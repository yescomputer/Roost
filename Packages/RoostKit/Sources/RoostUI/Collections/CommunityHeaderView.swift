import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

/// The top of a community's page, from the community read by ID: its name, description, member
/// count and rules, and whether the account has joined (only the observed `Member` and
/// `NonMember` roles are read). An open community can be joined after agreeing to its rules,
/// and left after a confirmation.
struct CommunityHeaderView: View {
  let community: CommunitySummary
  let owner: AccountRef
  /// When the latest remote community refresh began; absent for a cache-only page.
  let readStartedAt: ContinuousClock.Instant?
  let images: any ImageLoading
  let environment: MediaEnvironment
  @Environment(\.postActions.compose) private var compose
  @Environment(\.socialActions.memberships) private var memberships
  @Environment(\.openRoute) private var openRoute
  @Environment(\.readingDisplay.typography) private var typography
  @Environment(\.readingServices.preferences) private var preferences
  @State private var confirmingLeave = false
  @State private var showingRules = false

  var body: some View {
    EntityHeader(
      banner: banner, pictureSize: EntityHeaderMetrics.iconSize,
      squarePictureCorner: EntityHeaderMetrics.iconCorner(size: EntityHeaderMetrics.iconSize)
    ) {
      // The banner is across the top; the square under it keeps the community's symbol.
      EntityIcon(symbol: "person.3.fill")
    } actions: { trailing in
      // Membership and posting are sibling actions: one capsule family and one height, with at
      // most the join call prominent. Posting is offered only to members.
      if trailing {
        composeControl
        membershipControl
      } else {
        membershipControl
        composeControl
      }
    } identity: {
      EntityName(name: community.name, identifier: "community-name")
    } details: {
      details
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("community-header")
    .sheet(isPresented: $showingRules) { rulesSheet }
    .onChange(of: owner) { closeConfirmations() }
    .onChange(of: community.id) { closeConfirmations() }
  }

  /// The community's own banner, as a list's or a profile's: at the shape X gives it.
  private var banner: EntityBanner? {
    guard let url = community.banner, let resource = try? ImageVariantResolver.resolve(url)
    else { return nil }
    return EntityBanner(
      resource: resource, owner: owner, images: images, environment: environment,
      label: String(localized: "Community banner"), identifier: "community-banner-image",
      aspectRatio: EntityHeaderMetrics.communityBannerAspectRatio)
  }

  @ViewBuilder private var details: some View {
    membershipNote
    if let description = community.description?.trimmingCharacters(in: .whitespacesAndNewlines),
      !description.isEmpty
    {
      Text(description).font(typography.body)
        .readingLineSpacing(description, size: typography.bodySize).textSelection(.enabled)
    }
    if let members = community.memberCount {
      CountRow {
        CountLink(
          value: members, noun: CountLink.members(members),
          route: .communityMembers(community.id), identifier: "community-members-link")
      }
    }
    about
    if let rules = community.rules, !rules.isEmpty {
      DisclosureGroup {
        VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
          ForEach(rules.enumerated(), id: \.offset) { index, rule in
            VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
              Text(verbatim: "\(index + 1). \(rule.name)").font(.subheadline.bold())
                .foregroundStyle(.primary)
              if let detail = rule.description {
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
              }
            }
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, ReadingStyle.componentSpacing)
      } label: {
        Text("Rules")
      }
      // The rules expand in place: a disclosure row, not an action, so nothing takes the accent.
      .disclosureGroupStyle(.row)
      .accessibilityIdentifier("community-rules")
    }
  }

  @ViewBuilder private var composeControl: some View {
    if let compose, membershipStatus == .member {
      Button {
        compose.open(
          .community(
            CommunityDraftTarget(id: community.id, name: community.name, broadcast: true)),
          ComposeContext())
      } label: {
        EntityActionIcon(title: "Post to community", systemImage: "square.and.pencil")
      }
      .disabled(membershipBusy)
      .quietCapsuleAction()
      .accessibilityIdentifier("community-compose")
    }
  }

  /// What X says about joining and where the community came from, as its About tab does.
  @ViewBuilder private var about: some View {
    let policies = ["Open", "RestrictedJoinRequestsRequireModeratorApproval"]
    if policies.contains(community.joinPolicy ?? "") || community.createdAt != nil {
      VStack(alignment: .leading, spacing: ReadingStyle.inlineGap) {
        switch community.joinPolicy {
        case "Open":
          Label {
            Text("Anyone can join this community.").accessibilityIdentifier("community-about")
          } icon: {
            Image(systemName: "person.2")
          }
        case "RestrictedJoinRequestsRequireModeratorApproval":
          Label {
            Text("Moderators approve requests to join.").accessibilityIdentifier("community-about")
          } icon: {
            Image(systemName: "person.2")
          }
        default: EmptyView()
        }
        if let created = community.createdAt {
          if let creator = community.creatorUsername {
            routeLink(.user(.username(creator))) {
              Label {
                Text("Created \(ReadingDateFormat.absolute(created)) by @\(creator)")
              } icon: {
                Image(systemName: "calendar")
              }
              .overhangingTarget()
            }
            .buttonStyle(.plain).accessibilityIdentifier("community-creator")
          } else {
            Label {
              Text("Created \(ReadingDateFormat.absolute(created))")
            } icon: {
              Image(systemName: "calendar")
            }
          }
        }
      }
      .font(.footnote).foregroundStyle(.secondary)
    }
  }

  private var membershipStatus: CommunityMembershipStatus? {
    memberships?.status(community, owner: owner, readStartedAt: readStartedAt)
      ?? community.membershipStatus
  }

  private var membershipBusy: Bool {
    memberships?.isPending(community.id, owner: owner) == true
  }

  /// Membership remains the state action; posting is directly available beside it. While X is
  /// asked, the button keeps its place with a spinner inside.
  @ViewBuilder private var membershipControl: some View {
    switch membershipStatus {
    case .member:
      if let memberships, memberships.available {
        StatefulFollowButton(
          title: "Joined", prominent: false, pending: membershipBusy, asks: true,
          identifier: "community-membership"
        ) { confirmingLeave = true }
        .disabled(
          membershipBusy
            || !memberships.canChange(community, owner: owner, readStartedAt: readStartedAt)
        )
        .alert("Leave this community?", isPresented: $confirmingLeave) {
          Button("Leave", role: .destructive) {
            ReadingHaptic.press.play(preferences)
            change(false)
          }
        }
      } else {
        StatusChip(title: "Joined", systemImage: "checkmark")
      }
    case .nonMember where community.joinPolicy == "Open":
      if let memberships, memberships.available {
        StatefulFollowButton(
          title: "Join", prominent: true, pending: membershipBusy,
          asks: community.rules?.isEmpty == false, identifier: "community-membership"
        ) {
          if community.rules?.isEmpty == false { showingRules = true } else { change(true) }
        }
        .disabled(
          membershipBusy
            || !memberships.canChange(community, owner: owner, readStartedAt: readStartedAt))
      }
    case .requestRequired:
      if let memberships, memberships.requestsAvailable {
        StatefulFollowButton(
          title: "Ask to join", prominent: true, pending: membershipBusy, asks: true,
          identifier: "community-request-join"
        ) { showingRules = true }
        .disabled(
          membershipBusy
            || !memberships.canChange(community, owner: owner, readStartedAt: readStartedAt))
      }
    case .requestPending:
      StatusChip(title: "Pending approval", systemImage: "clock")
        .accessibilityIdentifier("community-request-pending")
    default: EmptyView()
    }
  }

  /// Explanations go under the button row, at the page's full width.
  @ViewBuilder private var membershipNote: some View {
    if !membershipBusy {
      switch membershipStatus {
      case .requestRequired:
        Text("A moderator must approve your request before you become a member.")
          .font(.footnote).foregroundStyle(.secondary)
      case .requestPending:
        Text(
          "Your request is awaiting moderator approval. It cannot be withdrawn from Roost yet."
        )
        .font(.footnote).foregroundStyle(.secondary)
      default: EmptyView()
      }
    }
  }

  private var isApprovalRequest: Bool { membershipStatus == .requestRequired }

  private func closeConfirmations() {
    confirmingLeave = false
    showingRules = false
  }

  /// The presented page owns its input and focus in the sheet's own environment.
  private var rulesSheet: some View {
    let request = isApprovalRequest
    return CommunityRulesSheet(
      community: community, isApprovalRequest: request,
      canSubmit: memberships?.canChange(community, owner: owner, readStartedAt: readStartedAt)
        == true
    ) { answer in
      ReadingHaptic.press.play(preferences)
      if request { requestToJoin(answer: answer) } else { change(true) }
    }
  }

  private func requestToJoin(answer: String) {
    guard let memberships else { return }
    let submittedAnswer = answer
    Task {
      _ = await memberships.requestToJoin(
        answer: submittedAnswer, community: community, owner: owner, readStartedAt: readStartedAt)
    }
  }

  private func change(_ desired: Bool) {
    guard let memberships else { return }
    Task {
      _ = await memberships.setMember(
        desired, community: community, owner: owner, readStartedAt: readStartedAt)
    }
  }

  @ViewBuilder private func routeLink<Label: View>(
    _ route: AppRoute, @ViewBuilder label: () -> Label
  ) -> some View {
    if let openRoute {
      Button(action: { openRoute.open(route) }, label: label)
    } else {
      NavigationLink(value: route, label: label)
    }
  }
}

/// Rules and optional input belong to the presented page, rather than its presenting header.
private struct CommunityRulesSheet: View {
  let community: CommunitySummary
  let isApprovalRequest: Bool
  let canSubmit: Bool
  let onSubmit: (String) -> Void
  @Environment(\.dismiss) private var dismiss
  @State private var answer = ""
  @FocusState private var answerFocused: Bool

  var body: some View {
    NavigationStack {
      ReadingForm {
        Section {
          if isApprovalRequest {
            Text("A moderator must approve your request before you become a member.")
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          Text("Members of \(community.name) agree to these rules.")
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        ForEach((community.rules ?? []).enumerated(), id: \.offset) { index, rule in
          Section {
            Text(verbatim: "\(index + 1). \(rule.name)")
              .font(.headline)
              .fixedSize(horizontal: false, vertical: true)
            if let detail = rule.description {
              Text(detail).fixedSize(horizontal: false, vertical: true)
            }
          }
        }
        if isApprovalRequest, let question = community.question, !question.isEmpty {
          Section {
            Text(question).font(.headline).fixedSize(horizontal: false, vertical: true)
            TextField("Your answer (optional)", text: $answer)
              .focused($answerFocused)
              .accessibilityIdentifier("community-request-answer")
          }
        }
      }
      .accessibilityIdentifier("community-rules-scroll")
      .navigationTitle("Rules")
      #if canImport(UIKit)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          ModalCloseButton {
            answerFocused = false
            dismiss()
          }
        }
        ToolbarItem(placement: .confirmationAction) {
          Group {
            if isApprovalRequest {
              ModalConfirmButton("Request") { submit() }
            } else {
              ModalConfirmButton("Agree and join") { submit() }
            }
          }
          .disabled(!canSubmit)
          .accessibilityIdentifier("community-agree-and-join")
        }
      }
    }
    .presentationDetents([.medium, .large])
    .onDisappear { answerFocused = false }
  }

  private func submit() {
    guard canSubmit else { return }
    answerFocused = false
    onSubmit(answer)
    dismiss()
  }
}
