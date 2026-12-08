#if DEBUG
  public import RoostAppleBridges
  public import Foundation
  import ImageIO
  import Photos
  import RoostIdentity
  public import RoostMedia
  public import RoostNetworking
  import RoostProtocol
  import Synchronization
  import RoostPlatform

  /// Explicit fixture-only verification: records this process's successful creations without
  /// reading the library. Neither real-account runs nor ordinary UI tests write receipts.
  nonisolated enum SyntheticPhotosReceipt {
    private struct Record: Codable {
      let id: String
      let video: Bool
    }
    private static let records = Mutex<[Record]>([])
    static func record(_ id: String, kind: MediaSaveKind) {
      let arguments = DevelopmentLaunchArguments.current
      guard arguments.contains("--roost-synthetic-timelines"),
        arguments.contains("--roost-synthetic-media-collection"),
        arguments.contains("--roost-system-photos")
      else { return }
      records.withLock { values in
        values.append(Record(id: id, video: kind == .video))
        let directory = URL.documentsDirectory.appendingPathComponent("roost-media-fixture")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(values) {
          try? data.write(
            to: directory.appendingPathComponent("photos-receipts.json"), options: .atomic)
        }
      }
    }
  }

  /// UI tests only: Photos without the system prompt or the real library. The first request is
  /// allowed; each save is only counted.
  public nonisolated final class SyntheticPhotoLibrary: PhotoLibrarySaving, Sendable {
    private let state: Mutex<(PhotoSaveAuthorization, [MediaSaveKind])>
    public init(authorization: PhotoSaveAuthorization = .notDetermined) {
      state = Mutex((authorization, []))
    }
    public var saved: [MediaSaveKind] { state.withLock { $0.1 } }
    public func authorization() async -> PhotoSaveAuthorization { state.withLock { $0.0 } }
    public func requestAuthorization() async -> PhotoSaveAuthorization {
      state.withLock {
        $0.0 = .allowed
        return .allowed
      }
    }
    public func save(_ file: URL, as kind: MediaSaveKind) async throws {
      guard FileManager.default.fileExists(atPath: file.path) else {
        throw CocoaError(.fileNoSuchFile)
      }
      state.withLock { $0.1.append(kind) }
    }
  }

  /// UI tests only: media files for the reserved `.invalid` synthetic host, written locally. A
  /// path ending in `.mp4` gets the start of an MP4 file, anything else a small PNG.
  public nonisolated struct SyntheticMediaFiles: FileDownloading {
    private let videoFile: URL?
    /// An opt-in system Photos check supplies a complete local clip instead of a header stub.
    /// The default counted-library tests continue to use their small synthetic header.
    public init(videoFile: URL? = nil) { self.videoFile = videoFile }
    public func download(_ url: URL, to destination: URL, maximumBytes: Int64) async throws
      -> DownloadedFile
    {
      guard url.host?.hasSuffix(".invalid") == true else { throw URLError(.cannotFindHost) }
      let body: Data
      if url.pathExtension == "mp4" {
        if let videoFile {
          guard videoFile.isFileURL else { throw URLError(.unsupportedURL) }
          let size = try videoFile.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
          guard size > 0, size <= min(maximumBytes, 1024 * 1024) else {
            throw FileDownloadError.tooLarge
          }
          body = try Data(contentsOf: videoFile)
        } else {
          body = Data([0, 0, 0, 24]) + Data("ftypisom".utf8) + Data(count: 12)
        }
      } else {
        // A 1×1 PNG.
        if DevelopmentLaunchArguments.current.contains("--roost-synthetic-media-collection") {
          body = try SyntheticGalleryImages.image(url)
        } else {
          body =
            Data(
              base64Encoded:
                "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
            ) ?? Data()
        }
      }
      guard body.count <= maximumBytes else { throw FileDownloadError.tooLarge }
      try body.write(to: destination)
      return DownloadedFile(
        url: destination, byteCount: Int64(body.count),
        contentType: url.pathExtension == "mp4" ? "video/mp4" : "image/png")
    }
  }
#endif
