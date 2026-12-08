import Foundation
import RoostDomain
import RoostIdentity
import Testing

private actor StubAudioSpaces: AudioSpaceServing {
  var spaceSummary: AudioSpaceSummary
  var broadcastSummary: LiveBroadcastSummary

  init(spaceSummary: AudioSpaceSummary, broadcastSummary: LiveBroadcastSummary) {
    self.spaceSummary = spaceSummary
    self.broadcastSummary = broadcastSummary
  }

  func updateSpace(_ updated: AudioSpaceSummary) { spaceSummary = updated }

  func space(_ id: String, owner: AccountRef) -> AudioSpaceSummary { spaceSummary }
  func broadcast(_ id: String, owner: AccountRef) -> LiveBroadcastSummary { broadcastSummary }
}

struct AudioSpaceCoordinatorTests {
  private let owner = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)

  @Test func test_SPACE_01_validatesHTTPSStreamsLifecyclesAndAccountSessionOwnership() async throws
  {
    let liveSpace = AudioSpaceSummary(
      id: "1vOGwMNP",
      title: "Swift 6 Weekly",
      state: .live,
      listenerCount: 84,
      speakers: [
        AudioSpaceSpeaker(
          id: UserIdentity(userID: "900002"), name: "Host", username: "host", role: .host)
      ],
      streamURL: URL(
        string: "https://prod-fastly.video.pscp.tv/Transcoding/v1/hls/1vOGwMNP/master.m3u8"),
      replaySeekable: false)
    let replayBroadcast = LiveBroadcastSummary(
      id: "1ZkJzQWP",
      title: "Keynote Replay",
      broadcasterName: "Presenter",
      broadcasterUsername: "presenter",
      isLive: false,
      replayAvailable: true,
      streamURL: URL(
        string: "https://prod-fastly.video.pscp.tv/Transcoding/v1/hls/1ZkJzQWP/master.m3u8"))
    let source = StubAudioSpaces(spaceSummary: liveSpace, broadcastSummary: replayBroadcast)
    let coordinator = AudioStreamCoordinator(source: source)
    await coordinator.synchronizeAccount(owner)

    let loadedSpace = try await coordinator.loadSpace("1vOGwMNP", owner: owner)
    #expect(loadedSpace == liveSpace)
    let loadedBroadcast = try await coordinator.loadBroadcast("1ZkJzQWP", owner: owner)
    #expect(loadedBroadcast == replayBroadcast)

    // Insecure or credentialed stream URLs are rejected before playback can start.
    await source.updateSpace(
      AudioSpaceSummary(
        id: "1vOGwMNP", title: "Insecure", state: .live,
        streamURL: URL(string: "http://example.invalid/live.m3u8")))
    await #expect(throws: AudioStreamSourceError.invalidStreamURL) {
      _ = try await coordinator.loadSpace("1vOGwMNP", owner: owner)
    }

    // Advancing account sessionGeneration supersedes older leases.
    let newerOwner = AccountRef(id: owner.id, sessionGeneration: 2)
    await coordinator.synchronizeAccount(newerOwner)
    await #expect(throws: OwnershipError.superseded) {
      _ = try await coordinator.loadBroadcast("1ZkJzQWP", owner: owner)
    }
  }
}
