import RoostDomain
import RoostIdentity
import SwiftUI

struct AccountAboutView: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.locale) private var locale
  @State private var model: ProfileReadModel<AccountAbout>
  init(target: UserIdentity, username: String, owner: AccountRef, source: any ProfileDetailsReading)
  {
    _model = State(
      initialValue: ProfileReadModel(
        fetch: { try await source.about(target, username: username, owner: owner) },
        merge: { $0.preservingKnown($1) }))
  }
  var body: some View {
    NavigationStack {
      ReadingForm {
        // Without details yet, the page's own state stands in the middle of it.
        if model.value != nil {
          if model.loading {
            StatusRow(working: Text("Loading…")).accessibilityIdentifier("profile-about-loading")
          }
          if model.failed {
            StatusRow(tone: .failure, Text("Could not read account details."), retry: retry)
              .accessibilityIdentifier("profile-about-error")
          }
        }
        if let value = model.value {
          if let date = value.createdAt {
            LabeledContent("Date joined", value: ReadingDateFormat.absolute(date))
          }
          if let place = value.basedIn {
            LabeledContent(
              "Account based in", value: ProfileRegionFormat.name(place, locale: locale)
            ).accessibilityIdentifier(
              "profile-about-based-in")
          }
          if let source = value.source { LabeledContent("Connected via", value: source) }
          if let count = value.usernameChanges {
            LabeledContent("Username changes", value: count.formatted()).accessibilityIdentifier(
              "profile-about-username-changes")
          }
          if let date = value.usernameChangedAt {
            LabeledContent(
              "Last username change", value: ReadingDateFormat.absolute(date))
          }
          if let blue = value.blueVerified {
            LabeledContent(
              "Verified subscription",
              value: blue ? String(localized: "Yes") : String(localized: "No"))
          }
          if let verified = value.verified {
            LabeledContent(
              "Verified account",
              value: verified ? String(localized: "Yes") : String(localized: "No"))
          }
          if let identity = value.identityVerified {
            LabeledContent(
              "Identity verified",
              value: identity ? String(localized: "Yes") : String(localized: "No"))
          }
          if let date = value.verifiedSince {
            LabeledContent(
              "Verified since", value: ReadingDateFormat.absolute(date))
          }
          if let affiliate = value.affiliate { LabeledContent("Affiliate", value: "@" + affiliate) }
          if let link = value.learnMore {
            Link("Learn more", destination: link).accessibilityIdentifier(
              "profile-about-learn-more")
          }
        }
      }
      .overlay {
        Group {
          if let value = model.value, !value.hasDisplayDetails {
            PageState(empty: Text("No account details provided."), systemImage: "info.circle")
              .accessibilityIdentifier("profile-about-empty")
          } else if model.value == nil {
            if model.failed {
              PageState(failure: Text("Could not read account details."), retry: retry)
                .accessibilityIdentifier("profile-about-error")
            } else if model.loading {
              PageState().accessibilityIdentifier("profile-about-loading")
            }
          }
        }
        .pageStateFade([
          model.value?.hasDisplayDetails, model.value != nil, model.failed, model.loading,
        ])
      }
      .navigationTitle("About this account")
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          ModalCloseButton { dismiss() }.accessibilityIdentifier("profile-about-done")
        }
      }
      .task { await model.load() }.onDisappear { model.stop() }
    }
    // A short list of facts: half height first, as the other light sheets open.
    .presentationDetents([.medium, .large])
    .accessibilityIdentifier("profile-about")
  }
  private var retry: RetryAction {
    RetryAction(identifier: "profile-about-retry") { Task { await model.load() } }
  }
}

struct ProfileFollowingContextView: View {
  let owner: AccountRef
  let user: UserIdentity
  @Environment(\.timelinePageVisible) private var active
  @Environment(\.socialActions.profileFollowingContexts) private var contexts
  @Environment(\.openRoute) private var openRoute
  private var target: FollowTarget { FollowTarget(owner: owner, user: user) }
  private var page: FollowingContextPage? {
    contexts?.failed.contains(target) == false ? contexts?.pages[target] : nil
  }
  /// Up to three names, listed the way the language joins them. Followed by "and others", the
  /// list stays a plain series so the sentence does not say "and" twice.
  private func names(closing: Bool) -> String {
    let values = (page?.users ?? []).prefix(3).compactMap { patch -> String? in
      if case .value(let name) = patch.username { return "@" + name }
      if case .value(let name) = patch.name { return name }
      return nil
    }
    return closing
      ? values.formatted(.list(type: .and))
      : values.formatted(.list(type: .and, width: .narrow))
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if let value = page, FollowingContextSummary(page: value, owner: owner, target: user).visible
      {
        let summary = FollowingContextSummary(page: value, owner: owner, target: user)
        let label = Group {
          if let count = summary.total, summary.showsTotal {
            Text("Followed by \(names(closing: false)) and others (\(count) total)")
          } else {
            Text("Followed by \(names(closing: true))")
          }
        }.lineLimit(2)
          .frame(maxWidth: .infinity, alignment: .leading)
          // The target hangs into the header's spacing, so the line keeps its own height.
          .overhangingTarget()
        Group {
          if let openRoute {
            Button {
              openRoute.open(.userDirectory(user, .known))
            } label: {
              label
            }
          } else {
            NavigationLink(value: AppRoute.userDirectory(user, .known)) {
              label
            }
          }
        }
        .buttonStyle(.plain).font(.footnote).foregroundStyle(.secondary)
        .accessibilityIdentifier("profile-followed-by")
        .transition(.opacity)
      }
    }
    // The line arrives after the profile; it fades in where it goes rather than appearing at
    // once (whether there is one is not known until X answers, so no room is kept for it).
    .animation(ReadingStyle.fade, value: page != nil)
    .task(id: active ? target : nil) {
      if active { contexts?.loadIfNeeded(target) }
    }
  }
}
