import AVFoundation
import Foundation
import RoostAppleBridges
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostNetworking
import RoostProtocol
import Synchronization
import Testing

private actor HLSFixtureFiles: FileDownloading {
  let root: URL
  private(set) var requests: [URL] = []
  let failure: String?
  init(root: URL, failure: String? = nil) {
    self.root = root
    self.failure = failure
  }
  func download(_ url: URL, to destination: URL, maximumBytes: Int64) throws -> DownloadedFile {
    requests.append(url)
    if url.pathExtension == "ts" {
      if failure == "cancel" { throw CancellationError() }
      if failure == "failure" { throw FileDownloadError.http(404) }
    }
    var data: Data
    if url.lastPathComponent == "master.m3u8" {
      data = Data(
        """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="Default",DEFAULT=YES,URI="audio/index.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=160x90,AUDIO="a"
        video/index.m3u8
        """.utf8)
    } else if url.lastPathComponent == "embedded-default.m3u8" {
      data = Data(
        """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="Embedded",DEFAULT=YES,AUTOSELECT=YES
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="Alternate",DEFAULT=NO,URI="audio/index.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=160x90,AUDIO="a"
        ts/index.m3u8
        """.utf8)
    } else if url.lastPathComponent == "range.m3u8" {
      let initialization = try Data(contentsOf: root.appendingPathComponent("video/init.mp4"))
      let names = try String(
        contentsOf: root.appendingPathComponent("video/index.m3u8"), encoding: .utf8
      )
      .split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("#") }
      var text = "#EXTM3U\n#EXT-X-MAP:URI=\"packed.mp4\",BYTERANGE=\"\(initialization.count)@0\"\n"
      var offset = initialization.count
      for name in names {
        let bytes = try Data(contentsOf: root.appendingPathComponent("video/" + name))
        text += "#EXTINF:1,\n#EXT-X-BYTERANGE:\(bytes.count)@\(offset)\npacked.mp4\n"
        offset += bytes.count
      }
      data = Data((text + "#EXT-X-ENDLIST\n").utf8)
    } else if url.lastPathComponent == "packed.mp4" {
      var packed = try Data(contentsOf: root.appendingPathComponent("video/init.mp4"))
      let names = try String(
        contentsOf: root.appendingPathComponent("video/index.m3u8"), encoding: .utf8
      )
      .split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("#") }
      for name in names {
        packed.append(try Data(contentsOf: root.appendingPathComponent("video/" + name)))
      }
      data = packed
    } else {
      data = try Data(contentsOf: root.appendingPathComponent(String(url.path.dropFirst())))
    }
    if failure == "duration", url.pathExtension == "m3u8" {
      let text = try #require(String(data: data, encoding: .utf8))
      data = Data(
        text.split(whereSeparator: \.isNewline).map {
          $0.hasPrefix("#EXTINF:") ? "#EXTINF:10," : String($0)
        }.joined(separator: "\n").utf8)
    }
    if failure == "corrupt", url.pathExtension == "ts" { data[0] = 0 }
    #expect(maximumBytes == (url.pathExtension == "m3u8" ? HLSPlaylist.maximumManifestBytes : .max))
    try data.write(to: destination)
    return DownloadedFile(url: destination, byteCount: Int64(data.count), contentType: nil)
  }
}

private actor HLSExportPhotos: PhotoLibrarySaving {
  private(set) var saves = 0
  func authorization() -> PhotoSaveAuthorization { .allowed }
  func requestAuthorization() -> PhotoSaveAuthorization { .allowed }
  func save(_ file: URL, as kind: MediaSaveKind) async throws {
    #expect(kind == .video)
    #expect(try await AVURLAsset(url: file).load(.isPlayable))
    saves += 1
  }
}

@Suite(.timeLimit(.minutes(1))) struct HLSExportTests {
  @Test(arguments: ["ts/index.m3u8", "ts-b/index.m3u8", "master.m3u8", "range.m3u8"])
  func realSegmentsExportToAPlayableMP4WithAudio(_ path: String) async throws {
    let fixtures = try #require(
      Bundle.module.url(forResource: "HLS", withExtension: nil, subdirectory: "Fixtures"))
    let files = HLSFixtureFiles(root: fixtures)
    let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: work) }
    let output = try await HLSFilePreparer().prepare(
      try #require(URL(string: "https://hls.example.invalid/" + path)),
      directory: work, downloader: files, validate: {})
    let asset = AVURLAsset(url: output)
    #expect(try await asset.load(.isPlayable))
    #expect(try await asset.loadTracks(withMediaType: .video).count == 1)
    let audioCount = try await asset.loadTracks(withMediaType: .audio).count
    #expect(audioCount == (path == "range.m3u8" ? 0 : 1))
    let duration = try await asset.load(.duration).seconds
    #expect(duration >= 2.9 && duration < 3.3)
    #expect(output.pathExtension == "mp4")
    let generator = AVAssetImageGenerator(asset: asset)
    for second in [0.5, 2.5] {
      let frame = try await generator.image(at: CMTime(seconds: second, preferredTimescale: 600))
      #expect(frame.image.width == 160 && frame.image.height == 90)
    }
    if audioCount == 1 {
      let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
      let audio = try #require(try await asset.loadTracks(withMediaType: .audio).first)
      let videoRange = try await video.load(.timeRange)
      let audioRange = try await audio.load(.timeRange)
      #expect(abs(videoRange.start.seconds - audioRange.start.seconds) < 0.12)
      #expect(abs(videoRange.duration.seconds - audioRange.duration.seconds) < 0.12)
    }
    if path == "range.m3u8" {
      #expect(await files.requests.count == 2)
    } else {
      #expect(await files.requests.count >= 4)
    }
  }

  @Test(arguments: ["photos", "share", "failure", "cancel", "duration", "corrupt"])
  func deliveryUsesTheExistingSaverAndCleansEveryJob(_ route: String) async throws {
    let fixtures = try #require(
      Bundle.module.url(forResource: "HLS", withExtension: nil, subdirectory: "Fixtures"))
    let files = HLSFixtureFiles(root: fixtures, failure: route)
    let photos = HLSExportPhotos()
    let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: work) }
    let saver = MediaSaver(downloader: files, library: photos, directory: work)
    let media = Media(
      id: .remote("SYNTHETIC-hls"), kind: .video, previewURL: nil,
      alt: nil, width: 160, height: 90, durationMilliseconds: 3000,
      variants: [
        .init(
          url: try #require(URL(string: "https://hls.example.invalid/ts/index.m3u8")),
          contentType: "application/vnd.apple.mpegurl", bitrate: nil)
      ], allowDownload: false)
    if route == "photos" {
      #expect(try await saver.save(media).kind == .video)
    } else if route == "share" {
      let file = try await saver.prepare(media)
      #expect(try await AVURLAsset(url: file.url).load(.isPlayable))
      file.close()
    } else if route == "cancel" {
      await #expect(throws: CancellationError.self) { try await saver.prepare(media) }
    } else if route == "duration" {
      await #expect(throws: MediaSaveFailure.hlsExportFailed) { try await saver.prepare(media) }
    } else if route == "corrupt" {
      await #expect(throws: MediaSaveFailure.hlsUnsupported) { try await saver.prepare(media) }
    } else {
      await #expect(throws: MediaSaveFailure.downloadFailed) { try await saver.prepare(media) }
    }
    #expect(await photos.saves == (route == "photos" ? 1 : 0))
    #expect(try FileManager.default.contentsOfDirectory(atPath: work.path).isEmpty)
  }

  @Test func embeddedDefaultAudioDoesNotFetchAlternateAudioRendition() async throws {
    let fixtures = try #require(
      Bundle.module.url(forResource: "HLS", withExtension: nil, subdirectory: "Fixtures"))
    let files = HLSFixtureFiles(root: fixtures)
    let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: work) }
    let output = try await HLSFilePreparer().prepare(
      try #require(URL(string: "https://hls.example.invalid/embedded-default.m3u8")),
      directory: work, downloader: files, validate: {})
    let asset = AVURLAsset(url: output)
    #expect(try await asset.load(.isPlayable))
    #expect(try await asset.loadTracks(withMediaType: .audio).count == 1)
    let requestedPaths = await files.requests.map(\.path)
    #expect(!requestedPaths.contains { $0.contains("/audio/") })
  }

  @Test(arguments: ["ts/index.m3u8", "master.m3u8"])
  func exportLeavesOnlyTheFinishedMP4InTheWorkDirectory(_ path: String) async throws {
    let fixtures = try #require(
      Bundle.module.url(forResource: "HLS", withExtension: nil, subdirectory: "Fixtures"))
    let files = HLSFixtureFiles(root: fixtures)
    let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: work) }
    let output = try await HLSFilePreparer().prepare(
      try #require(URL(string: "https://hls.example.invalid/" + path)),
      directory: work, downloader: files, validate: {})
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: work.path) == [output.lastPathComponent])
    #expect(try await AVURLAsset(url: output).load(.isPlayable))
  }

  @Test func preparedHLSLeaseRetainsOnlyCheckedVideoAndPostExportValidationFailureCleansStaging()
    async throws
  {
    let fixtures = try #require(
      Bundle.module.url(forResource: "HLS", withExtension: nil, subdirectory: "Fixtures"))
    let files = HLSFixtureFiles(root: fixtures)
    let photos = HLSExportPhotos()
    let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: work) }
    let saver = MediaSaver(downloader: files, library: photos, directory: work)
    let media = Media(
      id: .remote("SYNTHETIC-hls-lease"), kind: .video, previewURL: nil,
      alt: nil, width: 160, height: 90, durationMilliseconds: 3000,
      variants: [
        .init(
          url: try #require(URL(string: "https://hls.example.invalid/ts/index.m3u8")),
          contentType: "application/vnd.apple.mpegurl", bitrate: nil)
      ], allowDownload: false)
    let file = try await saver.prepare(media)
    let leaseDirectory = file.url.deletingLastPathComponent()
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: leaseDirectory.path) == [
        file.url.lastPathComponent
      ])
    #expect(try await AVURLAsset(url: file.url).load(.isPlayable))
    file.close()
    file.close()
    #expect(!FileManager.default.fileExists(atPath: leaseDirectory.path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: work.path).isEmpty)

    let stagingWork = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString)
    try FileManager.default.createDirectory(at: stagingWork, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: stagingWork) }
    let checks = Mutex(0)
    await #expect(throws: OwnershipError.superseded) {
      try await HLSFilePreparer().prepare(
        try #require(URL(string: "https://hls.example.invalid/ts/index.m3u8")),
        directory: stagingWork, downloader: HLSFixtureFiles(root: fixtures)
      ) {
        let count = checks.withLock { value in
          value += 1
          return value
        }
        if count == 2 { throw OwnershipError.superseded }
      }
    }
    #expect(checks.withLock { $0 } == 2)
    #expect(try FileManager.default.contentsOfDirectory(atPath: stagingWork.path).isEmpty)
  }
}
