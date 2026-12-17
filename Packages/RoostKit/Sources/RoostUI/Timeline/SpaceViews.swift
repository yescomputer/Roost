import AVKit
import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

struct SpaceListeningView: View {
  let spaceID: String
  let owner: AccountRef
  let environment: MediaEnvironment
  @Environment(\.readingServices.audioSpaceCoordinator) private var coordinator
  @Environment(\.readingServices.inlinePlaybackPool) private var pool
  @Environment(\.openURL) private var openURL
  @Environment(\.isPresented) private var isPresented
  @State private var model = SpacePlayerModel()

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        if model.loading {
          ProgressView("Loading Space…")
            .frame(maxWidth: .infinity).padding(.vertical, 40)
        } else if let summary = model.space {
          // One card: the state, the count or start time on the same line, the title, and the
          // player under it.
          VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
              Label(statusTitle(summary.state), systemImage: "waveform")
                .font(.subheadline.weight(.semibold))
                // A state, not a link: no accent. Live reads in the primary colour.
                .foregroundStyle(summary.state == .live ? Color.primary : .secondary)
                .accessibilityIdentifier("space-lifecycle")
              if let listeners = summary.listenerCount {
                Text(verbatim: "·").foregroundStyle(.secondary).accessibilityHidden(true)
                Text("\(listeners) listening")
                  .font(.footnote).foregroundStyle(.secondary)
              } else if let scheduled = summary.scheduledStart, summary.state == .scheduled {
                Text(verbatim: "·").foregroundStyle(.secondary).accessibilityHidden(true)
                HStack(spacing: 4) {
                  Text("Scheduled:")
                  ReadingDate(date: scheduled, exact: true, includesTime: true)
                }
                .font(.footnote).foregroundStyle(.secondary)
              }
            }
            Text(verbatim: summary.title)
              .font(.title3.weight(.semibold))
              .accessibilityIdentifier("space-title")
            if summary.streamURL != nil {
              SpaceTransportControls(
                model: model, pool: pool, environment: environment
              )
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .readingCard()

          if !summary.speakers.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
              Text("Speakers").font(.headline)
              ForEach(summary.speakers) { speaker in
                NavigationLink(value: AppRoute.user(.id(speaker.id))) {
                  HStack {
                    VStack(alignment: .leading, spacing: 2) {
                      Text(verbatim: speaker.name).font(ReadingStyle.name)
                      if let username = speaker.username {
                        Text(verbatim: "@" + username)
                          .font(ReadingStyle.metadata).foregroundStyle(.secondary)
                      }
                    }
                    Spacer()
                    Text(speaker.role == .host ? "Host" : "Speaker")
                      .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                  }
                  .frame(minHeight: ReadingStyle.minimumTap)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("space-speaker-" + speaker.id.userID)
              }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .readingCard()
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
              .buttonStyle(.borderedProminent)
              .accessibilityIdentifier("space-open-on-x")
            }
          }
          .accessibilityIdentifier("space-unavailable")
        } else {
          ContentUnavailableView(
            "Space unavailable", systemImage: "waveform",
            description: Text("This Space has ended or cannot be played right now.")
          )
          .accessibilityIdentifier("space-unavailable")
        }
      }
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
      VStack(alignment: .leading, spacing: 16) {
        if model.player.loading {
          ProgressView("Loading broadcast…")
            .frame(maxWidth: .infinity).padding(.vertical, 40)
        } else if let summary = model.player.broadcast {
          VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
            Label(
              summary.isLive ? "Live broadcast" : "Recorded broadcast",
              systemImage: "dot.radiowaves.left.and.right"
            )
            .font(.subheadline.weight(.semibold))
            // A state, not a link: no accent. Live reads in the primary colour.
            .foregroundStyle(summary.isLive ? Color.primary : .secondary)
            .accessibilityIdentifier("broadcast-lifecycle")
            Text(verbatim: summary.title)
              .font(.title3.weight(.semibold))
              .accessibilityIdentifier("broadcast-title")
            if let broadcaster = summary.broadcasterName {
              HStack(spacing: ReadingStyle.componentSpacing) {
                Text(verbatim: broadcaster).font(ReadingStyle.name)
                if let username = summary.broadcasterUsername {
                  Text(verbatim: "@" + username)
                    .font(ReadingStyle.metadata).foregroundStyle(.secondary)
                }
              }
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .readingCard()

          if let player = model.player.player {
            VideoPlayer(player: player)
              .aspectRatio(16 / 9, contentMode: .fit)
              .clipShape(RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius))
              .accessibilityIdentifier("broadcast-player")
          }

          if summary.streamURL != nil {
            SpaceTransportControls(
              model: model.player, pool: pool, environment: environment
            )
            .readingCard()
          }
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
              .buttonStyle(.borderedProminent)
              .accessibilityIdentifier("broadcast-open-on-x")
            }
          }
          .accessibilityIdentifier("broadcast-unavailable")
        } else {
          ContentUnavailableView(
            "Broadcast unavailable", systemImage: "dot.radiowaves.left.and.right",
            description: Text("This broadcast has ended or cannot be played right now.")
          )
          .accessibilityIdentifier("broadcast-unavailable")
        }
      }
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
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 12) {
        Button {
          model.togglePlayPause(pool: pool, environment: environment)
        } label: {
          Label(
            isRunning ? "Pause" : "Listen",
            systemImage: isRunning ? "pause.fill" : "play.fill"
          )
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
        Text("Audio stream could not be played.")
          .font(.footnote).foregroundStyle(.secondary)
          .accessibilityIdentifier("space-stream-failed")
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}
