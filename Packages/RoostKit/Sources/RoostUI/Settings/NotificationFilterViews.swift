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
    ReadingForm {
      Section {
        if let value = model.quality {
          Toggle(
            isOn: Binding(
              get: { value },
              set: { value in
                Task { await model.changeQuality(value) }
              })
          ) {
            HStack(spacing: ReadingStyle.columnSpacing) {
              Text("Quality filter")
              if model.qualityPending {
                ProgressView().controlSize(.small)
              }
            }
          }.disabled(!model.qualityWritable).accessibilityIdentifier("x-quality-filter")
        } else if !model.loading {
          StatusRow(tone: .unknown, Text("Quality filter value unavailable"))
            .accessibilityIdentifier("x-quality-unknown")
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
              HStack(spacing: ReadingStyle.columnSpacing) {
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
      // The page's own state, last: one retry, on the failed read, else on the change whose
      // result is unknown, else on the values X did not return.
      Section {
        NotificationWriteStatus(
          outcome: model.outcome, dispatched: model.dispatched,
          retry: canRetry && !model.failed ? retry("Read again") : nil)
        if model.loading { StatusRow(working: Text("Loading…")) }
        if model.failed {
          StatusRow(
            tone: .failure, Text("Could not read X notification settings."),
            retry: canRetry ? retry("Retry") : nil
          )
          .accessibilityIdentifier("x-notification-read-error")
        } else if canRetry, model.outcome != .unknown {
          StatusRow(
            tone: .unknown, Text("Some notification settings unknown"), retry: retry("Read again")
          )
          .accessibilityIdentifier("x-notification-unknown")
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
  fileprivate func retry(_ title: LocalizedStringKey) -> RetryAction {
    RetryAction(title: title, disabled: model.busy, identifier: "x-notification-refresh") {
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
    ReadingList {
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
          CommunityNotificationDetail(model: model, community: community)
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
/// One joined community's notification setting, read-only in Roost.
private struct CommunityNotificationDetail: View {
  let model: CommunityNotificationsModel
  let community: JoinedCommunity
  var body: some View {
    ReadingForm {
      Section {
        if model.selected == community.id, let value = model.setting?.pinnedTweet {
          LabeledContent(
            "Pinned posts",
            value: value ? String(localized: "Enabled") : String(localized: "Disabled")
          )
          .accessibilityIdentifier("x-community-pinned-value")
        } else if !model.loading, !model.failed {
          // While the setting is read, the progress row stands for it; "unavailable" describes
          // this community's setting when no read has returned its value.
          StatusRow(
            tone: .unknown, Text("Pinned post setting unavailable"), retry: read("Read again")
          )
          .accessibilityIdentifier("x-community-pinned-unknown")
        }
        if model.loading { StatusRow(working: Text("Loading…")) }
        if model.failed {
          StatusRow(
            tone: .failure, Text("Could not read X notification settings."),
            retry: model.loading ? nil : read("Retry"))
        }
      } footer: {
        Text(
          "X has not confirmed which notification channels this setting changes. It is read-only in Roost."
        )
        .accessibilityIdentifier("x-community-notification-readonly")
      }
    }
    .navigationTitle(community.name)
    .task(id: community.id) { await model.loadIfNeeded(community.id) }
    .refreshable { await model.load(community.id) }
  }
  private func read(_ title: LocalizedStringKey) -> RetryAction {
    RetryAction(title: title, identifier: "x-community-notification-refresh") {
      Task { await model.load(community.id) }
    }
  }
}

struct NotificationWriteStatus: View {
  let outcome: PostActionOutcome?
  let dispatched: Bool
  /// Reads again when the result is unknown; see `StatusRow`.
  var retry: RetryAction? = nil
  var body: some View {
    // The switch itself shows a confirmed change; only an unfinished one says anything.
    switch outcome {
    case .confirmed: EmptyView()
    case .unknown:
      StatusRow(
        tone: .unknown, Text("The result is unknown. Read from X before making another change."),
        retry: retry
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
