import RoostDomain
import RoostIdentity
import SwiftUI

@MainActor public struct XNotificationFeatures {
  public let keywords: MutedKeywordsModel
  public let settings: NotificationFiltersModel
  public let communities: CommunityNotificationsModel

  package init(
    keywords: MutedKeywordsModel,
    settings: NotificationFiltersModel,
    communities: CommunityNotificationsModel
  ) {
    self.keywords = keywords
    self.settings = settings
    self.communities = communities
  }
}
struct NotificationFiltersView: View {
  let model: NotificationFiltersModel
  let communities: CommunityNotificationsModel
  let owner: AccountRef
  var body: some View {
    Form {
      Section {
        if let value = model.quality {
          Toggle(
            isOn: Binding(
              get: { value },
              set: { value in
                Task { await model.changeQuality(value) }
              })
          ) {
            HStack(spacing: 8) {
              Text("Quality filter")
              if model.qualityPending {
                ProgressView().controlSize(.small)
              }
            }
          }.disabled(!model.qualityWritable).accessibilityIdentifier("x-quality-filter")
        } else {
          Text("Quality filter value unavailable").accessibilityIdentifier("x-quality-unknown")
        }
      }
      Section("Muted notifications") {
        ForEach(AdvancedNotificationFilter.allCases, id: \.self) { field in
          if let value = model.advanced?.values[field.rawValue] {
            Toggle(
              isOn: Binding(
                get: { value },
                set: { value in
                  Task { await model.changeAdvanced(field, to: value) }
                })
            ) {
              HStack(spacing: 8) {
                Text(field.title)
                if model.isPending(field) {
                  ProgressView().controlSize(.small)
                }
              }
            }.disabled(!model.advancedWritable).accessibilityIdentifier(
              "x-advanced-" + field.rawValue)
          } else {
            LabeledContent(field.title, value: String(localized: "Unknown"))
          }
        }
      }
      Section {
        NavigationLink("Community notifications") {
          CommunityNotificationsView(model: communities, owner: owner)
        }.accessibilityIdentifier("open-community-notifications")
      }
      Section {
        NotificationWriteStatus(outcome: model.outcome, dispatched: model.dispatched)
        if model.loading { StatusRow(working: Text("Loading…")) }
        // A failed read carries its own retry; a value X left unknown is read again here.
        if model.failed {
          StatusRow(
            tone: .failure, Text("Could not read X notification settings."),
            retry: canRetry ? retry : nil
          )
          .accessibilityIdentifier("x-notification-read-error")
        } else if canRetry {
          Button("Retry", action: retry.perform)
            .disabled(model.busy).accessibilityIdentifier("x-notification-refresh")
        }
      }
    }.navigationTitle("Notification filters")
      .task(id: owner) {
        guard !Task.isCancelled else { return }
        await model.loadIfNeeded()
      }
      .refreshable { await model.load() }
  }
}
extension NotificationFiltersView {
  fileprivate var canRetry: Bool {
    !model.loading
      && (model.failed || model.quality == nil || model.advanced == nil
        || model.outcome == .unknown)
  }
  fileprivate var retry: RetryAction {
    RetryAction(disabled: model.busy, identifier: "x-notification-refresh") {
      Task { await model.load() }
    }
  }
}
extension AdvancedNotificationFilter {
  var title: LocalizedStringKey {
    switch self {
    case .notFollowing: "People you do not follow"
    case .notFollowedBy: "People who do not follow you"
    case .newUsers: "New accounts"
    case .defaultProfileImage: "People with a default profile image"
    case .noConfirmedEmail: "People without a confirmed email"
    case .noConfirmedPhone: "People without a confirmed phone"
    }
  }
}
struct CommunityNotificationsView: View {
  let model: CommunityNotificationsModel
  let owner: AccountRef
  var body: some View {
    List {
      if model.loading && !model.directoryLoaded { InlineState(loading: Text("Loading…")) }
      if model.directoryFailed {
        InlineState(
          failure: Text("Could not read joined communities."),
          retry: RetryAction(disabled: model.loading, identifier: "x-communities-retry") {
            Task { await model.load() }
          }
        )
        .accessibilityIdentifier("x-communities-read-error")
      }
      ForEach(model.communities) { community in
        NavigationLink {
          Form {
            if model.selected == community.id, let value = model.setting?.pinnedTweet {
              LabeledContent(
                "Pinned posts",
                value: value ? String(localized: "Enabled") : String(localized: "Disabled")
              )
              .accessibilityIdentifier("x-community-pinned-value")
            } else if model.selected == community.id, !model.loading {
              // While the setting is read, the progress row below stands for it; "unavailable"
              // only describes this community's read that ended without a value.
              Text("Pinned post setting unavailable").accessibilityIdentifier(
                "x-community-pinned-unknown")
            }
            Text(
              "X has not confirmed which notification channels this setting changes. It is read-only in Roost."
            )
            .accessibilityIdentifier("x-community-notification-readonly")
            if model.loading { StatusRow(working: Text("Loading…")) }
            let canRetry =
              !model.loading
              && (model.failed || model.selected != community.id
                || model.setting?.pinnedTweet == nil)
            let retry = RetryAction(identifier: "x-community-notification-refresh") {
              Task { await model.load(community.id) }
            }
            if model.failed {
              StatusRow(
                tone: .failure, Text("Could not read X notification settings."),
                retry: canRetry ? retry : nil)
            } else if canRetry {
              Button("Retry", action: retry.perform)
                .accessibilityIdentifier("x-community-notification-refresh")
            }
          }.navigationTitle(community.name)
            .task(id: community.id) { await model.loadIfNeeded(community.id) }
            .refreshable { await model.load(community.id) }
        } label: {
          Text(verbatim: community.name)
        }
        .accessibilityIdentifier("x-community-notifications-" + community.id)
      }
      if model.directoryLoaded, model.communities.isEmpty {
        InlineState(empty: Text("No joined communities"))
      }
    }.navigationTitle("Community notifications")
      .task(id: owner) {
        guard !Task.isCancelled else { return }
        await model.loadIfNeeded()
      }
      .refreshable { await model.load() }
  }
}
struct NotificationWriteStatus: View {
  let outcome: PostActionOutcome?
  let dispatched: Bool
  var body: some View {
    // The switch itself shows a confirmed change; only an unfinished one says anything.
    switch outcome {
    case .confirmed: EmptyView()
    case .unknown:
      StatusRow(
        tone: .unknown, Text("The result is unknown. Read from X before making another change.")
      )
      .accessibilityIdentifier("x-filter-unknown")
    case .refused(let codes):
      let reason = codes.map(String.init).joined(separator: ", ")
      StatusRow(tone: .failure, Text("X refused this change (\(reason))."))
        .accessibilityIdentifier("x-filter-refused")
    case .notSent:
      if dispatched {
        StatusRow(
          tone: .unknown,
          Text("The result is unknown. Read from X before making another change.")
        )
        .accessibilityIdentifier("x-filter-unknown")
      } else {
        StatusRow(tone: .failure, Text("This change was not sent."))
          .accessibilityIdentifier("x-filter-not-sent")
      }
    case nil: EmptyView()
    }
  }
}
