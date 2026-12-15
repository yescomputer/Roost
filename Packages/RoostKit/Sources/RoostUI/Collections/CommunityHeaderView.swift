import Foundation
import RoostDomain
import RoostIdentity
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
  @Environment(\.postActions.compose) private var compose
  @Environment(\.socialActions.memberships) private var memberships
  @Environment(\.socialActions.pinning) private var pinning
  @Environment(\.openRoute) private var openRoute
  @Environment(\.dynamicTypeSize) private var dynamicType
  @State private var confirmingLeave = false
  @State private var showingRules = false

  var body: some View {
    VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
      Text(community.name).font(.headline)
      let layout =
        dynamicType.isAccessibilitySize
        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
        : AnyLayout(HStackLayout(alignment: .center, spacing: 8))
      layout {
        membershipControl
        if let compose {
          Button {
            compose.open(
              .community(
                CommunityDraftTarget(id: community.id, name: community.name, broadcast: true)),
              ComposeContext(author: nil, text: nil))
          } label: {
            // A symbol drawn as text keeps the line's height, so this capsule matches the
            // membership button's.
            Label {
              Text("Post to community")
            } icon: {
              Text(Image(systemName: "square.and.pencil"))
            }
          }
          .disabled(membershipStatus != .member || membershipBusy)
          .buttonStyle(.bordered).minimumTapTarget(alignment: .leading)
          .accessibilityIdentifier("community-compose")
        }
      }
      // Membership and posting are sibling actions: one capsule family and one height, with at
      // most the join call prominent.
      .controlSize(.regular).buttonBorderShape(.capsule)
      membershipNote
      pinStatus
      if let description = community.description {
        Text(description).readingLineSpacing(description, size: 17).textSelection(.enabled)
      }
      if let members = community.memberCount {
        routeLink(.communityMembers(community.id)) {
          HStack(spacing: 4) {
            ReadingCount(value: members).bold()
            Text(verbatim: ReadingCountNoun.members.title(for: members)).foregroundStyle(.secondary)
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
          }.font(.subheadline).minimumTapTarget(alignment: .leading)
        }
        .buttonStyle(.plain).accessibilityIdentifier("community-members-link")
      }
      about
      if let rules = community.rules, !rules.isEmpty {
        DisclosureGroup {
          VStack(alignment: .leading, spacing: 8) {
            ForEach(rules.enumerated(), id: \.offset) { index, rule in
              VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "\(index + 1). \(rule.name)").font(.subheadline.bold())
                  .foregroundStyle(.primary)
                if let detail = rule.description {
                  Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
              }
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.top, 6)
        } label: {
          Text("Rules")
        }
        // The rules expand in place: a disclosure row, not an action, so nothing takes the accent.
        .disclosureGroupStyle(.row)
        .accessibilityIdentifier("community-rules")
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("community-header")
    .sheet(isPresented: $showingRules) { rulesSheet }
    .onChange(of: owner) { closeConfirmations() }
    .onChange(of: community.id) { closeConfirmations() }
  }

  /// Pinning from the page menu confirms here, as a list header does.
  @ViewBuilder private var pinStatus: some View {
    if let pinning, pinning.available, pinning.owner == owner {
      if let confirmation = pinning.confirmation,
        confirmation.target == .community(community.id)
      {
        Label {
          Text(confirmation.pinned ? "Pinned to Home" : "Unpinned from Home")
        } icon: {
          Image(systemName: "checkmark.circle").accessibilityHidden(true)
        }
        .font(.callout).accessibilityElement(children: .combine)
        .accessibilityIdentifier("community-pin-confirmed")
      }
    }
  }

  /// What X says about joining and where the community came from, as its About tab does.
  @ViewBuilder private var about: some View {
    let policies = ["Open", "RestrictedJoinRequestsRequireModeratorApproval"]
    if policies.contains(community.joinPolicy ?? "") || community.createdAt != nil {
      VStack(alignment: .leading, spacing: 4) {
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
              .minimumTapTarget(alignment: .leading)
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

  /// Membership remains the state action; posting is directly available beside it.
  @ViewBuilder private var membershipControl: some View {
    if membershipBusy {
      ProgressView("Updating membership…")
        .accessibilityIdentifier("community-membership-busy")
    } else {
      switch membershipStatus {
      case .member:
        if let memberships, memberships.available {
          Button {
            confirmingLeave = true
          } label: {
            Text("Joined")
          }
          .accessibilityIdentifier("community-membership")
          .buttonStyle(.bordered).minimumTapTarget(alignment: .leading)
          .disabled(
            !memberships.canChange(community, owner: owner, readStartedAt: readStartedAt)
          )
          .alert(
            "Leave this community?", isPresented: $confirmingLeave
          ) {
            Button("Leave", role: .destructive) { change(false) }
          }
        } else {
          Label("Joined", systemImage: "checkmark").foregroundStyle(.secondary)
        }
      case .nonMember where community.joinPolicy == "Open":
        if let memberships, memberships.available {
          Button {
            if community.rules?.isEmpty == false { showingRules = true } else { change(true) }
          } label: {
            Text("Join")
          }
          .buttonStyle(.borderedProminent).minimumTapTarget(alignment: .leading)
          .accessibilityIdentifier("community-membership")
          .disabled(!memberships.canChange(community, owner: owner, readStartedAt: readStartedAt))
        }
      case .requestRequired:
        if let memberships, memberships.requestsAvailable {
          Button {
            showingRules = true
          } label: {
            Text("Ask to join")
          }
          .buttonStyle(.borderedProminent).minimumTapTarget(alignment: .leading)
          .disabled(!memberships.canChange(community, owner: owner, readStartedAt: readStartedAt))
          .accessibilityIdentifier("community-request-join")
        }
      case .requestPending:
        Label("Pending approval", systemImage: "clock")
          .accessibilityIdentifier("community-request-pending")
      default: EmptyView()
      }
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
      Form {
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
          Button("Cancel", role: .cancel) {
            answerFocused = false
            dismiss()
          }
        }
        ToolbarItem(placement: .confirmationAction) {
          Group {
            if isApprovalRequest {
              Button("Request") {
                submit()
              }

            } else {
              Button("Agree and join") {
                submit()
              }

            }
          }
          .buttonStyle(.borderedProminent)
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
