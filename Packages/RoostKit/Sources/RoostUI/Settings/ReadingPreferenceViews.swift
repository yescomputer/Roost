import RoostDomain
import RoostIdentity
import SwiftUI

@MainActor func readingPreferenceToggle(
  key: RoostDomain.PreferenceKey, preferences: PreferencesModel,
  owner: AccountRef? = nil
) -> some View {
  // The title is already localized; it is shown as is rather than looked up again as a key.
  PreferenceToggle(
    title: Text(verbatim: preferenceTitle(key)), key: key, preferences: preferences, owner: owner)
}

struct PreferenceToggle: View {
  let title: Text
  let key: RoostDomain.PreferenceKey
  let preferences: PreferencesModel
  let owner: AccountRef?
  init(
    _ title: LocalizedStringKey, key: RoostDomain.PreferenceKey, preferences: PreferencesModel,
    owner: AccountRef? = nil
  ) {
    self.init(title: Text(title), key: key, preferences: preferences, owner: owner)
  }
  init(
    title: Text, key: RoostDomain.PreferenceKey, preferences: PreferencesModel,
    owner: AccountRef? = nil
  ) {
    self.title = title
    self.key = key
    self.preferences = preferences
    self.owner = owner
  }
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  var body: some View {
    // A row the switch brings with it (a stepper, a picker) slides in or out with the switch.
    Toggle(
      isOn: Binding(
        get: { preferences.enabled(key, owner: owner) },
        set: { preferences.set(key, value: $0 ? "on" : "off", owner: owner) }
      ).animation(ReadingStyle.motion(reduced: reduceMotion))
    ) { title }
    .disabled(!preferences.canWrite(key, owner: owner))
    .accessibilityIdentifier("setting-" + key.rawValue)
  }
}

struct SearchHistorySettingsSection: View {
  let preferences: PreferencesModel
  let owner: AccountRef
  let history: SearchHistoryModel
  @State private var confirmingClear = false
  @State private var turningOff = false

  var body: some View {
    Section {
      Toggle(
        "Save search history",
        isOn: Binding(
          get: { history.enabled },
          set: { save in
            preferences.set(.saveSearchHistory, value: save ? "on" : "off", owner: owner)
            if !save { turningOff = true }
          })
      )
      .disabled(!preferences.canWrite(.saveSearchHistory, owner: owner))
      .accessibilityIdentifier("setting-saveSearchHistory")
      .alert("Clear recent searches?", isPresented: $turningOff) {
        Button("Keep history", role: .cancel) {}
        Button("Clear search history", role: .destructive) { history.clear() }
      } message: {
        Text("If you keep them, previous searches stay hidden until you turn history back on.")
      }
      Button("Clear search history", role: .destructive) { confirmingClear = true }
        .disabled(history.clearing)
        .alert("Clear recent searches?", isPresented: $confirmingClear) {
          Button("Cancel", role: .cancel) {}
          Button("Clear search history", role: .destructive) { history.clear() }
        } message: {
          Text("This removes this account’s recent searches from this device.")
        }
      if history.clearFailed {
        StatusRow(tone: .failure, Text("Could not clear search history."))
      }
    } footer: {
      Text(
        "Only affects recent searches for this account on this device. Searches are still sent to X."
      )
    }
  }
}

struct DisclosureFilterSection: View {
  let preferences: PreferencesModel
  let owner: AccountRef

  var body: some View {
    Section {
      readingPreferenceToggle(key: .hideAIPosts, preferences: preferences, owner: owner)
      if preferences.enabled(.hideAIPosts, owner: owner) {
        readingPreferenceToggle(key: .keepFollowedAI, preferences: preferences, owner: owner)
        readingPreferenceToggle(key: .keepBookmarkedAI, preferences: preferences, owner: owner)
      }
      readingPreferenceToggle(key: .hidePaidPosts, preferences: preferences, owner: owner)
    } header: {
      Text("Post labels")
    } footer: {
      Text(
        "Hide posts labeled by X in Home, lists, communities, topics and search. Your own posts, profiles, bookmarks and conversations stay visible."
      )
    }
  }
}

struct PostDisplaySettingsView: View {
  let preferences: PreferencesModel
  var translation: TranslationSettingsModel? = nil
  var body: some View {
    AppearanceSettingsForm(preferences: preferences) {
      Section {
        Picker(
          preferenceTitle(.textSize),
          selection: Binding(
            get: { preferences.textSize }, set: { preferences.set(.textSize, value: $0.rawValue) })
        ) {
          ForEach(ReadingTextSize.allCases, id: \.self) { size in
            Text(preferenceValue(.textSize, size.rawValue)).tag(size)
          }
        }.disabled(!preferences.canWrite(.textSize)).accessibilityIdentifier("setting-text-size")
        Picker(
          preferenceTitle(.readingDensity),
          selection: Binding(
            get: { preferences.readingDensity },
            set: { preferences.set(.readingDensity, value: $0.rawValue) })
        ) {
          ForEach(ReadingDensity.allCases, id: \.self) { density in
            Text(preferenceValue(.readingDensity, density.rawValue)).tag(density)
          }
        }.disabled(!preferences.canWrite(.readingDensity))
          .accessibilityIdentifier("setting-readingDensity")
        Picker(
          preferenceTitle(.lineHeight),
          selection: Binding(
            get: { preferences.lineHeight },
            set: { preferences.set(.lineHeight, value: $0.rawValue) })
        ) {
          ForEach(ReadingLineHeight.allCases, id: \.self) { height in
            Text(preferenceValue(.lineHeight, height.rawValue)).tag(height)
          }
        }.disabled(!preferences.canWrite(.lineHeight))
          .accessibilityIdentifier("setting-lineHeight")
        Picker(
          preferenceTitle(.mediaSize),
          selection: Binding(
            get: { preferences.mediaSize },
            set: { preferences.set(.mediaSize, value: $0.rawValue) })
        ) {
          ForEach(MediaSize.allCases, id: \.self) { size in
            Text(preferenceValue(.mediaSize, size.rawValue)).tag(size)
          }
        }.disabled(!preferences.canWrite(.mediaSize))
          .accessibilityIdentifier("setting-mediaSize")
        readingPreferenceToggle(key: .collapseLongPosts, preferences: preferences)
        if preferences.collapseLongPosts {
          Stepper(
            value: Binding(
              get: { preferences.postLineLimit },
              set: { preferences.set(.postLineLimit, value: String($0)) }),
            in: PostLineLimit.range
          ) {
            Text("Show up to \(preferences.postLineLimit) lines")
          }.disabled(!preferences.canWrite(.postLineLimit))
            .accessibilityIdentifier("setting-postLineLimit")
        }
      } footer: {
        Text("Long posts can be expanded in the feed. Post details always show the full text.")
      }
      Section {
        Picker(
          preferenceTitle(.countDisplay),
          selection: Binding(
            get: { preferences.countDisplay },
            set: { preferences.set(.countDisplay, value: $0.rawValue) })
        ) {
          Text(preferenceValue(.countDisplay, CountDisplay.compact.rawValue)).tag(
            CountDisplay.compact)
          Text(preferenceValue(.countDisplay, CountDisplay.full.rawValue)).tag(CountDisplay.full)
        }.disabled(!preferences.canWrite(.countDisplay)).accessibilityIdentifier(
          "setting-countDisplay")
        NavigationLink(value: AppRoute.setting(.postActions)) {
          LabeledContent("Post action bar") {
            Text(verbatim: "\(preferences.effectiveTimelineActionArrangement.visibleActions.count)")
          }
        }
        .accessibilityIdentifier("open-post-actions-settings")
        readingPreferenceToggle(key: .showAuthorHandle, preferences: preferences)
        readingPreferenceToggle(key: .showVerificationBadge, preferences: preferences)
      } footer: {
        Text("Sharing remains available in the post menu.")
      }
      // Translation has its own page; this row names the service in use and opens it, so its
      // switches are set in one place.
      if let translation {
        Section {
          NavigationLink(value: AppRoute.setting(.translation)) {
            LabeledContent("Translation") {
              Text(verbatim: translation.activeProviderDisplayName)
            }
          }
          .accessibilityIdentifier("open-post-display-translation")
        }
      }
      PreferencesStatus(preferences: preferences)
    }
    .navigationTitle("Post display")
    .savingStatus(preferences.saving)
  }
}

struct PostActionBarSettingsView: View {
  let preferences: PreferencesModel

  private var arrangement: TimelineActionArrangement {
    preferences.effectiveTimelineActionArrangement
  }
  private var writable: Bool { preferences.canWrite(.timelineActionArrangement) }

  var body: some View {
    AppearanceSettingsForm(preferences: preferences) {
      Section {
        // Always in edit mode: drag handles to reorder, with the same moves in each row's menu
        // and as VoiceOver actions; the switch shows or hides the action.
        ForEach(arrangement.order.enumerated(), id: \.element) { index, action in
          Toggle(
            isOn: Binding(
              get: { arrangement.isVisible(action) },
              set: { visible in
                if let next = arrangement.setting(action, visible: visible) {
                  preferences.setTimelineActionArrangement(next)
                }
              })
          ) {
            // The switch says whether the action shows; dimming is kept for what is disabled.
            Label(timelinePostActionTitle(action), systemImage: timelinePostActionSymbol(action))
              .foregroundStyle(.primary)
          }
          .disabled(!writable || (arrangement.isVisible(action) && !arrangement.canHide(action)))
          .accessibilityIdentifier("post-action-toggle-" + action.rawValue)
          .readingContextMenu {
            if writable { moveActions(action, index: index) }
          }
          .accessibilityActions {
            if writable { moveActions(action, index: index) }
          }
          .moveDisabled(!writable)
          .deleteDisabled(true)
        }
        .onMove { source, destination in
          guard writable,
            let next = arrangement.moving(fromOffsets: source, toOffset: destination)
          else { return }
          preferences.setTimelineActionArrangement(next)
        }
      } header: {
        Text("Visible actions and order")
      } footer: {
        Text(
          "Choose which buttons appear below posts in timelines and their order. At least one action stays visible."
        )
      }

      Section {
        Button("Reset action bar") {
          preferences.setTimelineActionArrangement(.defaultValue)
        }
        .disabled(!writable || arrangement.isDefault)
        .accessibilityIdentifier("post-actions-reset")
      }

      PreferencesStatus(preferences: preferences)
    }
    .alwaysEditing(writable)
    .accessibilityIdentifier("post-actions-settings")
    .navigationTitle("Post action bar")
    .savingStatus(preferences.saving)
  }

  @ViewBuilder private func moveActions(_ action: TimelinePostAction, index: Int) -> some View {
    if index > 0 {
      Button("Move up", systemImage: "chevron.up") {
        if let next = arrangement.moving(action, by: -1) {
          preferences.setTimelineActionArrangement(next)
        }
      }
      .accessibilityIdentifier("post-action-move-up-" + action.rawValue)
    }
    if index < arrangement.order.count - 1 {
      Button("Move down", systemImage: "chevron.down") {
        if let next = arrangement.moving(action, by: 1) {
          preferences.setTimelineActionArrangement(next)
        }
      }
      .accessibilityIdentifier("post-action-move-down-" + action.rawValue)
    }
  }
}

/// How Roost moves between pages: where links open, when saved pages refresh, what tapping
/// Home again does and which bars give way to reading.
struct BrowsingSettingsView: View {
  let preferences: PreferencesModel
  private func positionPicker(_ key: RoostDomain.PreferenceKey, _ position: RefreshPosition)
    -> some View
  {
    Picker(
      preferenceTitle(key),
      selection: Binding(
        get: { position }, set: { preferences.set(key, value: $0.rawValue) })
    ) {
      ForEach(RefreshPosition.allCases, id: \.self) { value in
        Text(preferenceValue(key, value.rawValue)).tag(value)
      }
    }
    .disabled(!preferences.canWrite(key))
    .accessibilityIdentifier("setting-\(key.rawValue)")
  }

  var body: some View {
    ReadingForm {
      Section {
        readingPreferenceToggle(key: .inAppBrowser, preferences: preferences)
        readingPreferenceToggle(key: .automaticRefresh, preferences: preferences)
      } footer: {
        SettingsFooterLines {
          Text(
            "When enabled, web pages use Safari inside Roost. The browser's account may differ from your Roost account."
          )
          if preferences.automaticRefresh {
            Text("Saved pages refresh automatically when needed. Your reading position is kept.")
          } else {
            Text("Saved pages stay until you refresh them manually.")
          }
        }
      }
      Section {
        readingPreferenceToggle(key: .stripLinkTracking, preferences: preferences)
      } footer: {
        Text(
          "Remove common tracking tags when opening, copying or sharing web links. Recognized signed links stay unchanged."
        )
      }
      Section {
        positionPicker(.followingRefreshPosition, preferences.followingPosition)
        positionPicker(.otherRefreshPosition, preferences.otherPosition)
      } footer: {
        SettingsFooterLines {
          Text(
            "These choices apply to manual refreshes. Other feeds include For You, topics and lists."
          )
          Text("Following sorted by Popular always returns to the top after a refresh.")
        }
      }
      Section {
        Picker(
          preferenceTitle(.homeReselection),
          selection: Binding(
            get: { preferences.homeReselection },
            set: { preferences.set(.homeReselection, value: $0.rawValue) })
        ) {
          Text(preferenceValue(.homeReselection, HomeReselection.topThenRefresh.rawValue)).tag(
            HomeReselection.topThenRefresh)
          Text(preferenceValue(.homeReselection, HomeReselection.topAndRefresh.rawValue)).tag(
            HomeReselection.topAndRefresh)
          Text(preferenceValue(.homeReselection, HomeReselection.topThenReturn.rawValue)).tag(
            HomeReselection.topThenReturn)
        }.disabled(!preferences.canWrite(.homeReselection)).accessibilityIdentifier(
          "setting-homeReselection")
        Picker(
          preferenceTitle(.homeChrome),
          selection: Binding(
            get: { preferences.homeChrome },
            set: { preferences.set(.homeChrome, value: $0.rawValue) })
        ) {
          Text(preferenceValue(.homeChrome, HomeChrome.never.rawValue)).tag(HomeChrome.never)
          Text(preferenceValue(.homeChrome, HomeChrome.title.rawValue)).tag(HomeChrome.title)
          Text(preferenceValue(.homeChrome, HomeChrome.titleAndTabs.rawValue)).tag(
            HomeChrome.titleAndTabs)
        }.disabled(!preferences.canWrite(.homeChrome)).accessibilityIdentifier("setting-homeChrome")
        readingPreferenceToggle(key: .hideHomeComposer, preferences: preferences)
      } footer: {
        // The menus keep their choices short; what the chosen ones do is said here in full.
        SettingsFooterLines {
          Text(Self.reselectionDetail(preferences.homeReselection))
          if preferences.homeChrome == .titleAndTabs {
            Text(
              "While you scroll, the title bar hides and the tab bar shrinks to its selected tab."
            )
          }
          Text(
            "Scroll up to show the bars. They stay visible with Reduce Motion. With Home compose buttons hidden, you can still start a post from menus."
          )
        }
      }
      PreferencesStatus(preferences: preferences)
    }
    .navigationTitle("Browsing and navigation")
    .savingStatus(preferences.saving)
  }

  /// What tapping Home again does, in full, for the footer under the short menu choice.
  static func reselectionDetail(_ choice: HomeReselection) -> LocalizedStringKey {
    switch choice {
    case .topThenRefresh:
      "Tapping Home scrolls to the top; tapping it again at the top refreshes."
    case .topAndRefresh: "Every tap on Home scrolls to the top and refreshes."
    case .topThenReturn:
      "Tapping Home scrolls to the top; tapping it again returns to where you were."
    }
  }
}

struct PostingSettingsView: View {
  let preferences: PreferencesModel
  var body: some View {
    ReadingForm {
      Section {
        readingPreferenceToggle(key: .confirmLike, preferences: preferences)
        readingPreferenceToggle(key: .confirmFollow, preferences: preferences)
        readingPreferenceToggle(key: .confirmPost, preferences: preferences)
        Picker(
          preferenceTitle(.postSendDelay),
          selection: Binding(
            get: { preferences.postSendDelay },
            set: { preferences.set(.postSendDelay, value: $0.rawValue) })
        ) {
          ForEach(PostSendDelay.allCases, id: \.self) { delay in
            Text(preferenceValue(.postSendDelay, delay.rawValue)).tag(delay)
          }
        }.disabled(!preferences.canWrite(.postSendDelay)).accessibilityIdentifier(
          "setting-postSendDelay")
      } header: {
        Text("Confirm before acting")
      } footer: {
        SettingsFooterLines {
          Text("Review the account and target before sending. Cancelling makes no change on X.")
          Text(
            "Waiting replaces the post confirmation. Leaving Roost pauses the wait and keeps your draft."
          )
        }
      }
      Section {
        readingPreferenceToggle(key: .haptics, preferences: preferences)
      } footer: {
        Text(
          "A light tap when you like, repost or bookmark. Results play only after X confirms them."
        )
      }
      PreferencesStatus(preferences: preferences)
    }
    .navigationTitle("Posting and interactions")
    .savingStatus(preferences.saving)
  }
}

struct PlaybackSettingsView: View {
  let preferences: PreferencesModel
  var body: some View {
    ReadingForm {
      Section {
        Picker(
          preferenceTitle(.mediaAutoplay),
          selection: Binding(
            get: { preferences.mediaAutoplay },
            set: { preferences.set(.mediaAutoplay, value: $0.rawValue) })
        ) {
          Text(preferenceValue(.mediaAutoplay, MediaAutoplay.wifi.rawValue)).tag(MediaAutoplay.wifi)
          Text(preferenceValue(.mediaAutoplay, MediaAutoplay.always.rawValue)).tag(
            MediaAutoplay.always)
          Text(preferenceValue(.mediaAutoplay, MediaAutoplay.never.rawValue)).tag(
            MediaAutoplay.never)
        }.disabled(!preferences.canWrite(.mediaAutoplay)).accessibilityIdentifier(
          "setting-mediaAutoplay")
        Picker(
          preferenceTitle(.videoQuality),
          selection: Binding(
            get: { preferences.videoQuality },
            set: { preferences.set(.videoQuality, value: $0.rawValue) })
        ) {
          Text(preferenceValue(.videoQuality, VideoQuality.auto.rawValue)).tag(VideoQuality.auto)
          Text(preferenceValue(.videoQuality, VideoQuality.high.rawValue)).tag(VideoQuality.high)
          Text(preferenceValue(.videoQuality, VideoQuality.standard.rawValue)).tag(
            VideoQuality.standard)
          Text(preferenceValue(.videoQuality, VideoQuality.low.rawValue)).tag(VideoQuality.low)
        }.disabled(!preferences.canWrite(.videoQuality)).accessibilityIdentifier(
          "setting-videoQuality")
        Picker(
          preferenceTitle(.imageQuality),
          selection: Binding(
            get: { preferences.imageQuality },
            set: { preferences.set(.imageQuality, value: $0.rawValue) })
        ) {
          Text(preferenceValue(.imageQuality, SavedImageQuality.auto.rawValue)).tag(
            SavedImageQuality.auto)
          Text(preferenceValue(.imageQuality, SavedImageQuality.small.rawValue)).tag(
            SavedImageQuality.small)
          Text(preferenceValue(.imageQuality, SavedImageQuality.medium.rawValue)).tag(
            SavedImageQuality.medium)
          Text(preferenceValue(.imageQuality, SavedImageQuality.large.rawValue)).tag(
            SavedImageQuality.large)
          Text(preferenceValue(.imageQuality, SavedImageQuality.original.rawValue)).tag(
            SavedImageQuality.original)
        }.disabled(!preferences.canWrite(.imageQuality)).accessibilityIdentifier(
          "setting-image-quality")
      } footer: {
        // One group of choices, one footer: a line for each choice, in their order.
        SettingsFooterLines {
          Text("Videos start muted. Autoplay pauses in Low Power and Low Data Mode.")
          Text("Streaming adjusts to your connection. Saved videos keep the download quality.")
          Text("Automatic adapts to your connection and Low Power Mode.")
        }
      }
      Section {
        readingPreferenceToggle(key: .closeVideoAtEnd, preferences: preferences)
        readingPreferenceToggle(
          key: .landscapeVideoFullscreen,
          preferences: preferences)
      } footer: {
        Text("Videos stay open at the end while you share, save or use picture in picture.")
      }
      PreferencesStatus(preferences: preferences)
    }
    .navigationTitle("Playback and media")
    .savingStatus(preferences.saving)
  }
}

/// A footer that explains several settings of one group: a line for each, in their order.
struct SettingsFooterLines<Lines: View>: View {
  @ViewBuilder let lines: Lines
  var body: some View {
    VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) { lines }
  }
}
