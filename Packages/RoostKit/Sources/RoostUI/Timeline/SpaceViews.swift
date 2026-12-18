import AVKit
import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

struct SpaceListeningView: View {
  let spaceID: String
  let owner: AccountRef
  let images: any ImageLoading
  let environment: MediaEnvironment
  @Environment(\.readingServices.audioSpaceCoordinator) private var coordinator
  @Environment(\.readingServices.inlinePlaybackPool) private var pool
  @Environment(\.openURL) private var openURL
  @Environment(\.isPresented) private var isPresented
  @Environment(\.locale) private var locale
  @Environment(\.calendar) private var calendar
  @Environment(\.timeZone) private var timeZone
  @State private var model = SpacePlayerModel()

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: ReadingStyle.groupGap) {
        if model.loading {
          PageState(loading: Text("Loading Space…"))
        } else if let summary = model.space {
          // The state with the count or start time on one line, the title, then the player:
          // the same header as a broadcast's and a news story's.
          TopicPageHeader(
            status: Text(statusTitle(summary.state)), systemImage: "waveform",
            live: summary.state == .live, detail: detail(summary),
            title: Text(verbatim: summary.title), titleIdentifier: "space-title"
          ) {
            if summary.streamURL != nil {
              SpaceTransportControls(model: model, pool: pool, environment: environment)
            }
          }
          .accessibilityIdentifier("space-lifecycle")

          if !summary.speakers.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
              TopicPageSectionTitle(title: Text("Speakers"))
              ForEach(summary.speakers) { speaker in
                SpaceSpeakerRow(
                  speaker: speaker, owner: owner, images: images, environment: environment)
              }
            }
          }
        } else if coordinator?.isAvailable != true {
          ContentUnavailableView {
            Label("Spaces unavailable in Roost", systemImage: "waveform")
          } description: {
            Text("Spaces playback is not supported in this version of Roost yet.")
          } actions: {
            if let url = CanonicalLink.space(spaceID) {
              Button("Open on X") {
                openURL(url)
              }
              .emptyStateAction()
              .accessibilityIdentifier("space-open-on-x")
            }
          }
          .accessibilityIdentifier("space-unavailable")
        } else {
          PageState(
            failure: Text("Space unavailable"), systemImage: "waveform",
            description: Text("This Space has ended or cannot be played right now.")
          )
          .accessibilityIdentifier("space-unavailable")
        }
      }
      .pageStateFade([model.loading, model.space == nil])
      .padding(.vertical, 16)
      .readingColumn()
    }
    .navigationTitle("Space")
    #if os(iOS)
      .navigationBarTitleDisplayMode(.inline)
    #endif
    .accessibilityIdentifier("space-listening-page")
    // A pushed speaker profile covers the page and the audio keeps playing; leaving the page
    // or switching accounts stops it, as does releasing the page.
    .task(id: SpaceLoadKey(id: spaceID, owner: owner)) {
      await model.loadIfNeeded(
        .space(spaceID), owner: owner, coordinator: coordinator,
        pool: pool, environment: environment)
    }
    .onChange(of: isPresented) { if !isPresented { model.stop() } }
    .onDisappear { if !isPresented { model.stop() } }
  }

  private func detail(_ summary: AudioSpaceSummary) -> Text? {
    if let listeners = summary.listenerCount { return Text("\(listeners) listening") }
    if let scheduled = summary.scheduledStart, summary.state == .scheduled {
      return Text(
        "Scheduled: \(ReadingDate.text(scheduled, exact: true, includesTime: true, locale: locale, calendar: calendar, timeZone: timeZone))"
      )
    }
    return nil
  }

  private func statusTitle(_ state: AudioSpaceLifecycle) -> LocalizedStringKey {
    switch state {
    case .live: "Live Space"
    case .replayAvailable: "Recorded Space"
    case .scheduled: "Scheduled Space"
    case .ended: "Space ended"
    case .unavailable: "Space unavailable"
    }
  }
}

struct BroadcastListeningView: View {
  let broadcastID: String
  let owner: AccountRef
  let environment: MediaEnvironment
  @Environment(\.readingServices.audioSpaceCoordinator) private var coordinator
  @Environment(\.readingServices.inlinePlaybackPool) private var pool
  @Environment(\.openURL) private var openURL
  @Environment(\.isPresented) private var isPresented
  @State private var model = BroadcastListeningState()

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: ReadingStyle.groupGap) {
        if model.player.loading {
          PageState(loading: Text("Loading broadcast…"))
        } else if let summary = model.player.broadcast {
          TopicPageHeader(
            status: summary.isLive ? Text("Live broadcast") : Text("Recorded broadcast"),
            systemImage: "dot.radiowaves.left.and.right", live: summary.isLive,
            title: Text(verbatim: summary.title), titleIdentifier: "broadcast-title"
          ) {
            if let broadcaster = summary.broadcasterName {
              HStack(spacing: ReadingStyle.componentSpacing) {
                Text(verbatim: broadcaster).font(ReadingStyle.name)
                if let username = summary.broadcasterUsername {
                  Text(verbatim: "@" + username)
                    .font(ReadingStyle.metadata).foregroundStyle(.secondary)
                }
              }
            }
            if let player = model.player.player {
              VideoPlayer(player: player)
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius))
                .hairline(cornerRadius: ReadingStyle.mediaRadius)
                .accessibilityIdentifier("broadcast-player")
            }
            // The controls under the title, as a Space's are.
            if summary.streamURL != nil {
              SpaceTransportControls(model: model.player, pool: pool, environment: environment)
            }
          }
          .accessibilityIdentifier("broadcast-lifecycle")
        } else if coordinator?.isAvailable != true {
          ContentUnavailableView {
            Label("Broadcasts unavailable in Roost", systemImage: "dot.radiowaves.left.and.right")
          } description: {
            Text("Live broadcasts are not supported in this version of Roost yet.")
          } actions: {
            if let url = CanonicalLink.broadcast(broadcastID) {
              Button("Open on X") {
                openURL(url)
              }
              .emptyStateAction()
              .accessibilityIdentifier("broadcast-open-on-x")
            }
          }
          .accessibilityIdentifier("broadcast-unavailable")
        } else {
          PageState(
            failure: Text("Broadcast unavailable"), systemImage: "dot.radiowaves.left.and.right",
            description: Text("This broadcast has ended or cannot be played right now.")
          )
          .accessibilityIdentifier("broadcast-unavailable")
        }
      }
      .pageStateFade([model.player.loading, model.player.broadcast == nil])
      .padding(.vertical, 16)
      .readingColumn()
    }
    .navigationTitle("Broadcast")
    #if os(iOS)
      .navigationBarTitleDisplayMode(.inline)
    #endif
    .accessibilityIdentifier("broadcast-listening-page")
    .task(id: SpaceLoadKey(id: broadcastID, owner: owner)) {
      await model.player.loadIfNeeded(
        .broadcast(broadcastID), owner: owner, coordinator: coordinator,
        pool: pool, environment: environment)
    }
    .onChange(of: isPresented) { if !isPresented { model.player.stop() } }
    .onDisappear { if !isPresented { model.player.stop() } }
  }
}

@MainActor private final class BroadcastListeningState {
  let player = SpacePlayerModel()
}

/// A speaker as a people row elsewhere: avatar, name over handle, the role as a value, and the
/// chevron of a row that opens a profile (colour rule 2).
private struct SpaceSpeakerRow: View {
  let speaker: AudioSpaceSpeaker
  let owner: AccountRef
  let images: any ImageLoading
  let environment: MediaEnvironment
  var body: some View {
    NavigationLink(value: AppRoute.user(.id(speaker.id))) {
      HStack(spacing: ReadingStyle.columnSpacing) {
        ReadingAvatar(
          url: speaker.avatar, owner: owner, images: images, environment: environment)
        VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
          Text(verbatim: speaker.name).font(ReadingStyle.name).lineLimit(1)
          if let username = speaker.username {
            Text(verbatim: "@" + username)
              .font(ReadingStyle.metadata).foregroundStyle(.secondary).lineLimit(1)
          }
        }
        Spacer(minLength: ReadingStyle.columnSpacing)
        Text(speaker.role == .host ? "Host" : "Speaker")
          .font(ReadingStyle.metadata).foregroundStyle(.secondary)
        Image(systemName: "chevron.right")
          .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
          .accessibilityHidden(true)
      }
      .padding(.vertical, ReadingStyle.componentSpacing)
      .frame(minHeight: ReadingStyle.minimumTap)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityIdentifier("space-speaker-" + speaker.id.userID)
  }
}

private struct SpaceLoadKey: Hashable {
  let id: String
  let owner: AccountRef
}

private struct SpaceTransportControls: View {
  let model: SpacePlayerModel
  let pool: InlinePlaybackPool?
  let environment: MediaEnvironment

  private var isRunning: Bool {
    model.phase == .playing || model.phase == .preparing || model.phase == .buffering
  }

  var body: some View {
    VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
      HStack(spacing: ReadingStyle.columnSpacing) {
        Button {
          model.togglePlayPause(pool: pool, environment: environment)
        } label: {
          Label(
            isRunning ? "Pause" : "Listen",
            systemImage: isRunning ? "pause.fill" : "play.fill"
          )
          .symbolSwap(isRunning)
        }
        .buttonStyle(.borderedProminent)
        .accessibilityIdentifier("space-play-pause")

        if model.canSeek {
          Button {
            Task { await model.seek(by: -15) }
          } label: {
            Label("Back 15 seconds", systemImage: "gobackward.15").labelStyle(.iconOnly)
          }
          .buttonStyle(.bordered)
          .accessibilityIdentifier("space-seek-back")

          Button {
            Task { await model.seek(by: 15) }
          } label: {
            Label("Forward 15 seconds", systemImage: "goforward.15").labelStyle(.iconOnly)
          }
          .buttonStyle(.bordered)
          .accessibilityIdentifier("space-seek-forward")
        }

        if model.phase == .preparing || model.phase == .buffering {
          ProgressView().accessibilityIdentifier("space-buffering")
        }
      }
      // Large bordered controls are already tall enough to tap; their labels keep their size.
      .controlSize(.large)
      if model.phase == .failed {
        StatusRow(tone: .failure, Text("Audio stream could not be played."))
          .accessibilityIdentifier("space-stream-failed")
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}
