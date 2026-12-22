import Foundation
public import RoostDomain
import RoostIdentity
import SwiftUI

@MainActor public struct ExploreFeatures {
  public let source: (any ExploreDiscovering)?
  public let settings: ExploreSettingsModel
  public let locations: ExploreLocationsModel
  public let feedback: TrendFeedbackModel
  /// The trends Explore last opened with, for the search page's Explore card.
  public let glance: ExploreGlanceModel

  package init(
    source: (any ExploreDiscovering)?,
    settings: ExploreSettingsModel,
    locations: ExploreLocationsModel,
    feedback: TrendFeedbackModel,
    glance: ExploreGlanceModel
  ) {
    self.source = source
    self.settings = settings
    self.locations = locations
    self.feedback = feedback
    self.glance = glance
  }
}

struct ExplorePage: View {
  let account: AccountRef
  let reading: ReadingServices
  @State private var model: ExplorePageModel
  /// The shown section's posts; Refresh reads them again in place, keeping the page.
  @State private var timelineBox = OwnedTimelinePageModel()
  private var timeline: TimelinePageModel { timelineBox.model }
  init(account: AccountRef, reading: ReadingServices) {
    self.account = account
    self.reading = reading
    _model = State(initialValue: ExplorePageModel(owner: account))
  }
  private func query(_ value: ExploreOverview, _ selected: ExploreSegment) -> QueryIdentity {
    selected.id == value.initialID
      ? QueryIdentity(account: account.id, timeline: .explore)
      : QueryIdentity(
        account: account.id, timeline: .exploreSegment, owner: selected.id,
        child: selected.timelineID)
  }
  var body: some View {
    VStack(spacing: 0) {
      if let value = model.value, let selected = model.selection {
        // The section choice pins over the posts as every timeline page's section controls do,
        // under the bar's scroll edge, instead of standing apart above the list.
        TimelinePageView(
          query: query(value, selected),
          account: account, reader: reading.reader, images: reading.images,
          environment: reading.network.environment, seen: reading.seen, model: timeline
        )
        .sectionControls(
          id: SectionsToken(
            segments: value.segments.map { [$0.id, $0.label] }, selected: selected.id)
        ) {
          ExploreSegmentControl(
            segments: value.segments, initialID: value.initialID, selected: selected,
            select: model.select)
        }
        .background {
          // The opening section's first trends stay for the search page's Explore card.
          if selected.id == value.initialID, let glance = reading.explore?.glance {
            ExploreGlanceRecorder(
              timeline: timeline, glance: glance, account: account,
              query: query(value, selected))
          }
        }
      } else if model.loading {
        PageState(loading: Text("Loading…"))
      } else if model.failed {
        PageState(
          failure: Text("Could not load Explore"),
          description: Text("Check your connection, then try again."),
          retry: RetryAction(disabled: model.loading, identifier: "explore-retry") {
            Task { await load() }
          }
        )
        .accessibilityElement(children: .contain).accessibilityIdentifier("explore-read-error")
      }
    }
    .pageStateFade([model.value != nil, model.loading, model.failed])
    // With Explore already on screen, a read that fails says so in a bar over it instead of
    // a second page squeezed under the posts.
    .pageStatusBars(edge: .top) {
      if model.failed, model.value != nil {
        PageStatusBar(tone: .failure, Text("Could not load Explore")) {
          PageStatusBarButton("Retry", identifier: "explore-retry") { Task { await load() } }
            .disabled(model.loading)
        }
        .accessibilityIdentifier("explore-read-error")
      }
    }
    .animation(ReadingStyle.fade, value: model.failed && model.value != nil)
    // One title: inline in the bar, with the section choice under it instead of a second
    // large heading.
    .navigationTitle("Explore")
    #if os(iOS)
      .navigationBarTitleDisplayMode(.inline)
    #endif
    .toolbar {
      ToolbarItem(placement: .primaryAction) {
        if let features = reading.explore {
          NavigationLink {
            ExploreSettingsView(
              model: features.settings, locations: features.locations, owner: account)
          } label: {
            Label("Explore settings", systemImage: "gearshape")
          }
          .secondaryToolbarTool()
          .accessibilityIdentifier("open-explore-settings")
        }
      }
      ToolbarItem(placement: .primaryAction) {
        Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }
          .secondaryToolbarTool()
          .disabled(model.loading).accessibilityIdentifier("explore-refresh")
      }
    }
    // Coming back from a pushed trend, post or settings keeps the loaded page and its place.
    .task(id: account) {
      await model.loadIfNeeded(owner: account, source: reading.explore?.source)
    }
  }
  private struct SectionsToken: Hashable {
    let segments: [[String]]
    let selected: String
  }
  private func load() async { await model.load(owner: account, source: reading.explore?.source) }
  /// Reads the sections again, then the shown section's posts in place.
  private func refresh() async {
    await load()
    guard let value = model.value, let selected = model.selection,
      timeline.owns(query: query(value, selected), account: account)
    else { return }
    await timeline.refresh()
  }
}

/// Records the trends of Explore's opening section as they are shown. Its own view, so only it
/// follows the rows.
private struct ExploreGlanceRecorder: View {
  let timeline: TimelinePageModel
  let glance: ExploreGlanceModel
  let account: AccountRef
  let query: QueryIdentity
  var body: some View {
    Color.clear.frame(width: 0, height: 0)
      .onChange(of: timeline.rowsRevision, initial: true) {
        guard timeline.owns(query: query, account: account) else { return }
        let trends = timeline.rows.lazy.flatMap(\.children).compactMap { child -> ExploreTrend? in
          if case .trend(let trend) = child.content { return trend }
          return nil
        }
        glance.record(Array(trends.prefix(ExploreGlanceModel.kept * 2)), owner: account)
      }
      .accessibilityHidden(true)
  }
}

/// Explore's sections: a menu that shows the chosen one in the accent (colour rule 3). A lone
/// section only says its name when the page title doesn't already.
private struct ExploreSegmentControl: View {
  let segments: [ExploreSegment]
  let initialID: String
  let selected: ExploreSegment
  let select: @MainActor (String) -> Void
  var body: some View {
    if segments.count > 1 {
      ReadingMenu {
        Picker("Explore segment", selection: Binding(get: { selected.id }, set: select)) {
          ForEach(segments) { segment in
            Text(verbatim: ExploreSegmentLabel.shown(segment, initialID: initialID)).tag(segment.id)
          }
        }
      } label: {
        MenuValueLabel { Text(verbatim: ExploreSegmentLabel.shown(selected, initialID: initialID)) }
      }.accessibilityIdentifier("explore-segments")
    } else if !ExploreSegmentLabel.repeatsTitle(selected.label) {
      Text(verbatim: selected.label).font(.subheadline.weight(.semibold))
        .frame(minHeight: ReadingStyle.minimumTap)
    }
  }
}

/// What Explore's section menu calls a section X names.
nonisolated enum ExploreSegmentLabel {
  /// Whether X named a section after the page itself ("Explore"), in either language.
  static func repeatsTitle(_ label: String) -> Bool {
    [String(localized: "Explore"), "Explore"].contains {
      label.localizedCaseInsensitiveCompare($0) == .orderedSame
    }
  }

  /// X names Explore's first section after the page; in the menu under that title it reads as
  /// the section it is, as X's own tab does: For You.
  static func shown(_ segment: ExploreSegment, initialID: String) -> String {
    segment.id == initialID && repeatsTitle(segment.label)
      ? String(localized: "For You") : segment.label
  }
}

struct NewsStoryView: View {
  let id: String
  let account: AccountRef
  let reading: ReadingServices
  @State private var model: NewsStoryModel
  @State private var timelineBox = OwnedTimelinePageModel()
  private var timeline: TimelinePageModel { timelineBox.model }
  init(id: String, account: AccountRef, reading: ReadingServices) {
    self.id = id
    self.account = account
    self.reading = reading
    _model = State(initialValue: NewsStoryModel(owner: account))
  }
  private struct Target: Hashable {
    let id: String
    let owner: AccountRef
  }
  var body: some View {
    VStack(spacing: 0) {
      if let story = model.value, let selected = model.selection {
        // The summary scrolls with the posts and the story's tabs pin under the bar, as a
        // community page's header and sections do; a fixed-height summary box left a gap or
        // scrolled on its own.
        TimelinePageView(
          query: query(selected),
          account: account, reader: reading.reader, images: reading.images,
          environment: reading.network.environment, seen: reading.seen, model: timeline
        )
        // The header's cell already sets it in the reading column, as the posts below it are.
        .ownerHeader(id: model.revision) { summary(story) }
        .sectionControls(id: "\(model.revision)-\(selected.id)") {
          Picker("Story posts", selection: Binding(get: { selected.id }, set: model.select)) {
            ForEach(story.timelines) { timeline in Text(verbatim: timeline.label).tag(timeline.id) }
          }.categoryPickerStyle().accessibilityIdentifier("news-story-tabs")
        }
      } else if let story = model.value {
        ScrollView {
          VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
            summary(story)
            InlineState(empty: Text("No posts to show"))
              .accessibilityIdentifier("news-story-empty")
          }
          .padding(.vertical, ReadingStyle.rowTop)
          .readingColumn()
        }
      } else if model.loading {
        PageState(loading: Text("Loading…"))
      } else if model.failed {
        PageState(
          failure: Text("Could not load this story"),
          description: Text("Check your connection, then try again."),
          retry: RetryAction(disabled: model.loading, identifier: "news-story-retry") {
            Task { await load() }
          }
        )
        .accessibilityElement(children: .contain).accessibilityIdentifier("news-story-error")
      }
    }
    .pageStateFade([model.value != nil, model.loading, model.failed])
    // A story already shown keeps its place when reading it again fails: a bar says so.
    .pageStatusBars(edge: .top) {
      if model.failed, model.value != nil {
        PageStatusBar(tone: .failure, Text("Could not load this story")) {
          PageStatusBarButton("Retry", identifier: "news-story-retry") { Task { await load() } }
            .disabled(model.loading)
        }
        .accessibilityIdentifier("news-story-error")
      }
    }
    .animation(ReadingStyle.fade, value: model.failed && model.value != nil)
    .navigationTitle("News story")
    .toolbar {
      Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }
        .secondaryToolbarTool()
        .disabled(model.loading).accessibilityIdentifier("news-story-refresh")
    }
    // Coming back from a pushed post or profile keeps the story and its place.
    .task(id: Target(id: id, owner: account)) {
      await model.loadIfNeeded(id: id, owner: account, source: reading.explore?.source)
    }
  }
  private func query(_ selected: ExploreSegment) -> QueryIdentity {
    QueryIdentity(account: account.id, timeline: .newsStory, owner: id, child: selected.timelineID)
  }
  private func refresh() async {
    await load()
    guard let selected = model.selection, timeline.owns(query: query(selected), account: account)
    else { return }
    await timeline.refresh()
  }
  /// The same header as a Space's or a broadcast's: the story's topics as its status line, its
  /// title, then the summary and the note on how it was written.
  private func summary(_ story: ExploreStory) -> some View {
    TopicPageHeader(
      status: story.topics.isEmpty
        ? Text("News story") : Text(verbatim: story.topics.joined(separator: " · ")),
      systemImage: "newspaper",
      title: story.title.map { Text(verbatim: $0) }, titleIdentifier: "news-story-title"
    ) {
      if let summary = story.summary {
        Text(verbatim: summary).textSelection(.enabled).accessibilityIdentifier(
          "news-story-summary")
      } else {
        Text("No summary is available.").foregroundStyle(.secondary)
          .accessibilityIdentifier("news-story-summary-missing")
      }
      Text(
        verbatim: story.disclaimer
          ?? String(localized: "Generated by Grok. It may contain errors.")
      )
      .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier(
        "news-story-disclaimer")
    }
  }
  private func load() async {
    await model.load(id: id, owner: account, source: reading.explore?.source)
  }
}

struct ConnectPeopleView: View {
  let account: AccountRef
  let reading: ReadingServices
  @State private var creators = false
  var body: some View {
    TimelinePageView(
      query: QueryIdentity(
        account: account.id, timeline: .connectPeople, child: creators ? "creators" : nil),
      account: account, reader: reading.reader, images: reading.images,
      environment: reading.network.environment, seen: reading.seen
    )
    // Pinned over the people as section controls, as on every other timeline page.
    .sectionControls(id: creators) {
      Picker("People", selection: $creators) {
        Text("Suggested for you").tag(false)
        Text("Creators for you").tag(true)
      }.categoryPickerStyle()
        .accessibilityIdentifier("connect-people-tabs")
    }
    .navigationTitle("Discover people")
  }
}

struct ExploreSettingsView: View {
  let model: ExploreSettingsModel
  let locations: ExploreLocationsModel
  let owner: AccountRef
  var body: some View {
    ReadingForm {
      if let value = model.value {
        Section {
          Toggle(
            isOn: Binding(
              get: { value.useCurrentLocation },
              set: { enabled in Task { await model.change(.currentLocation, to: enabled) } })
          ) {
            HStack(spacing: ReadingStyle.columnSpacing) {
              Text("Show content in this location")
              if model.isPending(.currentLocation) { ProgressView().controlSize(.small) }
            }
          }
          .disabled(!model.canChange("use_current_location"))
          .accessibilityIdentifier("explore-current-location")
          Toggle(
            isOn: Binding(
              get: { value.usePersonalizedTrends },
              set: { enabled in Task { await model.change(.personalizedTrends, to: enabled) } })
          ) {
            HStack(spacing: ReadingStyle.columnSpacing) {
              Text("Personalized trends")
              if model.isPending(.personalizedTrends) { ProgressView().controlSize(.small) }
            }
          }
          .disabled(!model.canChange("use_personalized_trends"))
          .accessibilityIdentifier("explore-personalized-trends")
        } footer: {
          Text("X decides your current location. Roost does not request location access.")
        }
        Section {
          if value.places.isEmpty {
            InlineState(empty: Text("No selected location"))
              .accessibilityIdentifier("explore-places-empty")
          } else {
            ForEach(value.places.enumerated(), id: \.offset) { _, place in
              Text(verbatim: place.at(["name"])?.stringValue ?? "")
                .accessibilityIdentifier("explore-selected-location")
            }
          }
          NavigationLink("Choose a location") {
            ExploreLocationsView(model: locations, settings: model, owner: owner)
          }.disabled(!model.canChooseLocation)
            .accessibilityIdentifier("open-explore-locations")
          if !value.places.isEmpty {
            Button("Clear selected locations") { Task { await model.clearPlaces() } }
              .disabled(!model.canChange("places")).accessibilityIdentifier("explore-clear-places")
          }
        } header: {
          Text("Locations")
        } footer: {
          if value.useCurrentLocation {
            Text("Turn off current location to choose a location.")
              .accessibilityIdentifier("explore-location-disabled-reason")
          }
        }
      } else if !model.loading {
        StatusRow(
          tone: .unknown, Text("Explore settings are unknown."),
          retry: carrier == .unknownValue ? retry("Read again") : nil
        )
        .accessibilityIdentifier("explore-settings-unknown")
      }
      // The page's own state, last, with one retry on the status it answers.
      Section {
        ExploreSettingsWriteStatus(
          model: model, retry: carrier == .unknownResult ? retry("Read again") : nil)
        if model.placesRecovery == .available {
          Button("Undo location change") { Task { await model.undoPlaces() } }
            .disabled(!model.canChange("places")).accessibilityIdentifier("explore-undo-location")
        }
        if model.placesRecovery == .conflict {
          StatusRow(
            tone: .unknown, Text("Explore settings changed on X. Undo is unavailable."),
            retry: carrier == .conflict ? retry("Read again") : nil
          )
          .accessibilityIdentifier("explore-places-conflict")
        }
        if model.placesRecovery == .awaitingRead {
          StatusRow(
            tone: .unknown, Text("Read from X to check whether the location change took effect."),
            retry: carrier == .awaitingRead ? retry("Read again") : nil
          )
          .accessibilityIdentifier("explore-places-awaiting-read")
        }
        if model.loading || model.placeBusy { StatusRow(working: Text("Loading…")) }
        if model.failed {
          StatusRow(
            tone: .failure, Text("Could not read Explore settings."),
            retry: carrier == .failure ? retry("Retry") : nil
          )
          .accessibilityIdentifier("explore-settings-error")
        }
      }
    }.navigationTitle("Explore settings")
      .task(id: owner) {
        guard !Task.isCancelled else { return }
        await model.loadIfNeeded()
      }
      .refreshable { await model.load() }
  }

  /// The status that carries the page's one retry.
  private enum RetryCarrier { case failure, unknownValue, unknownResult, awaitingRead, conflict }
  private var carrier: RetryCarrier? {
    guard !model.loading else { return nil }
    if model.failed { return .failure }
    if model.value == nil { return .unknownValue }
    if model.result?.outcome == .unknown { return .unknownResult }
    if model.placesRecovery == .awaitingRead { return .awaitingRead }
    if model.placesRecovery == .conflict { return .conflict }
    return nil
  }
  private func retry(_ title: LocalizedStringKey) -> RetryAction {
    RetryAction(
      title: title, disabled: model.busy || model.cooldown.waiting,
      identifier: "explore-settings-refresh"
    ) { Task { await model.load() } }
  }
}

struct ExploreLocationsView: View {
  let model: ExploreLocationsModel
  let settings: ExploreSettingsModel
  let owner: AccountRef
  @State private var prefix = ""
  private struct Search: Hashable {
    let prefix: String
    let owner: AccountRef
  }
  var body: some View {
    ReadingList {
      if model.loading { InlineState(loading: Text("Loading…")) }
      if let selection = model.selection {
        let chosen = Set(
          settings.value?.places.compactMap { $0.at(["place_id"])?.stringValue } ?? [])
        ForEach(selection.choices) { location in
          // A row that picks a value (colour rule 3): the name in the primary colour, and a
          // check on the location already chosen.
          Button {
            Task { await settings.select(location, from: selection) }
          } label: {
            HStack(spacing: ReadingStyle.columnSpacing) {
              VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
                Text(verbatim: location.name).foregroundStyle(Color.primary)
                Text(verbatim: location.type).font(.footnote).foregroundStyle(.secondary)
              }
              Spacer(minLength: 0)
              if chosen.contains(location.id) {
                Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint)
                  .accessibilityHidden(true)
              }
            }
            .contentShape(Rectangle())
          }.disabled(!settings.canChooseLocation)
            .accessibilityAddTraits(chosen.contains(location.id) ? .isSelected : [])
            .accessibilityIdentifier("explore-location-" + location.id)
        }
        if selection.choices.isEmpty {
          InlineState(empty: Text("No locations found."))
            .accessibilityIdentifier("explore-locations-empty")
        }
      }
      if model.failed {
        StatusRow(
          tone: .failure, Text("Could not read locations."),
          retry: RetryAction { Task { await model.search(prefix, owner: owner) } }
        )
        .accessibilityIdentifier("explore-locations-error")
      }
      ExploreSettingsWriteStatus(model: settings)
    }.navigationTitle("Locations").searchable(text: $prefix, prompt: "Search locations")
      // The previous results stay listed while typing; they change when the new read answers.
      .task(id: Search(prefix: prefix, owner: owner)) {
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        await model.search(prefix, owner: owner)
      }
      .task(id: owner) {
        await settings.loadIfNeeded()
      }
      .onDisappear { model.stop() }

  }
}

struct ExploreSettingsWriteStatus: View {
  let model: ExploreSettingsModel
  var retry: RetryAction? = nil
  var body: some View {
    if let result = model.result, case .notSent(let cause) = result.outcome, !result.dispatched {
      if result.localRetryAfter != nil {
        if model.cooldown.waiting {
          StatusRow(
            tone: .failure, Text("This change was not sent. Try again after the waiting period.")
          )
          .accessibilityIdentifier("x-filter-not-sent")
        } else {
          StatusRow(tone: .failure, Text("This change was not sent. You can try again now."))
            .accessibilityIdentifier("x-filter-not-sent")
        }
      } else {
        StatusRow(tone: .failure, Text(verbatim: ExploreSettingsFailure.message(cause)))
          .accessibilityIdentifier("x-filter-not-sent")
      }
    } else {
      NotificationWriteStatus(
        outcome: model.result?.outcome, dispatched: model.result?.dispatched ?? false,
        retry: retry)
    }
    LocalRequestCooldownNotice(cooldown: model.cooldown)
  }
}

enum ExploreSettingsFailure {
  static func message(_ cause: FailureCategory) -> String {
    switch cause {
    case .changed:
      String(
        localized:
          "This change was not sent because settings or location choices changed. Read from X again, then choose a location again if needed."
      )
    case .invalidState:
      String(
        localized:
          "This change was not sent because the saved settings are incomplete. Read from X again before making a change."
      )
    case .offline, .timeout, .nameResolution, .connection, .tlsClosed:
      String(
        localized:
          "This change was not sent because the connection failed. Check your connection, then try again."
      )
    case .tls:
      String(
        localized:
          "This change was not sent because a secure connection could not be established. Try again later."
      )
    case .cancelled, .superseded:
      String(
        localized:
          "This change was not sent because the operation or account session ended. Reopen Explore settings before trying again."
      )
    default:
      String(
        localized:
          "This change was not sent. Read from X again to check the required settings before trying again."
      )
    }
  }
}
