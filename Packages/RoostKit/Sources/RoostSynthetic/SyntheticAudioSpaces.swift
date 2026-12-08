#if DEBUG
  import Foundation
  public import RoostDomain
  public import RoostIdentity

  /// Offline synthetic Audio Space and Live Broadcast metadata adapter for local verification.
  public actor SyntheticAudioSpaces: AudioSpaceServing {
    public init() {}

    public func space(_ id: String, owner: AccountRef) async throws -> AudioSpaceSummary {
      let state: AudioSpaceLifecycle =
        id.hasSuffix("-replay")
        ? .replayAvailable
        : id.hasSuffix("-ended") ? .ended : id.hasSuffix("-scheduled") ? .scheduled : .live
      return AudioSpaceSummary(
        id: id,
        title: "Swift 6 Architecture Weekly (\(id))",
        state: state,
        startedAt: state != .scheduled
          ? Date(timeIntervalSince1970: 1_760_000_000) : nil,
        scheduledStart: state == .scheduled
          ? Date(timeIntervalSince1970: 1_760_086_400) : nil,
        listenerCount: state == .live ? 42 : nil,
        speakers: [
          AudioSpaceSpeaker(
            id: UserIdentity(userID: "202"),
            name: "Mina Park",
            username: "minapark",
            role: .host
          ),
          AudioSpaceSpeaker(
            id: UserIdentity(userID: "303"),
            name: "Devon Lin",
            username: "devonlin",
            role: .speaker
          ),
        ],
        streamURL: (state == .live || state == .replayAvailable)
          ? URL(
            string:
              "https://prod-fastly-us-west-2.video.pscp.tv/Transcoding/v1/hls/\(id)/playlist.m3u8")
          : nil,
        replaySeekable: state == .replayAvailable
      )
    }

    public func broadcast(_ id: String, owner: AccountRef) async throws -> LiveBroadcastSummary {
      let isLive = !id.hasSuffix("-ended")
      return LiveBroadcastSummary(
        id: id,
        title: "Systems Design Live (\(id))",
        broadcasterName: "Mina Park",
        broadcasterUsername: "minapark",
        isLive: isLive,
        replayAvailable: !isLive,
        viewerCount: isLive ? 128 : nil,
        thumbnailURL: nil,
        streamURL: URL(
          string:
            "https://prod-fastly-us-west-2.video.pscp.tv/Transcoding/v1/hls/\(id)/master.m3u8")
      )
    }
  }
#endif
