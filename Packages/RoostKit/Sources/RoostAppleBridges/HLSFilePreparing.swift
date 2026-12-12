public import Foundation
import RoostMedia
public import RoostNetworking

public nonisolated protocol HLSFilePreparing: Sendable {
  func prepare(
    _ playlist: URL, directory: URL, downloader: any FileDownloading,
    validate: @escaping @Sendable () async throws -> Void
  ) async throws -> URL
}

/// Fetches finite, clear HLS resources through the same credential-free downloader as MP4.
/// No remote URL is handed to AVFoundation; export uses only files owned by this operation.
/// Segments download a few at a time and are appended in playlist order inside a dedicated
/// staging directory that is removed before returning so callers retain only the exported MP4.
/// `validate` runs once the downloads are assembled and once after export, not around every
/// segment; the caller validates before starting.
public nonisolated struct HLSFilePreparer: HLSFilePreparing {
  public init() {}
  @concurrent public func prepare(
    _ playlist: URL, directory: URL, downloader: any FileDownloading,
    validate: @escaping @Sendable () async throws -> Void
  ) async throws -> URL {
    let staging = directory.appendingPathComponent(
      "hls-staging-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: staging) }
    var worker = HLSDownloadWorker(directory: staging, downloader: downloader)
    let video = try await worker.resolve(playlist)
    let localVideo = try await worker.assemble(video.segments)
    let localAudio: URL?
    if let audio = video.audio {
      let resolved = try await worker.resolve(audio)
      guard resolved.audio == nil else { throw HLSFailure.unsupportedLayout }
      localAudio = try await worker.assemble(resolved.segments)
    } else {
      localAudio = nil
    }
    try await validate()
    let output = directory.appendingPathComponent("hls-export.mp4")
    do {
      try await HLSVideoExport.export(
        video: localVideo, audio: localAudio, output: output,
        expectedDuration: video.segments.reduce(0) { $0 + $1.duration })
      try await validate()
    } catch {
      try? FileManager.default.removeItem(at: output)
      throw error
    }
    return output
  }
}

private nonisolated struct HLSDownloadWorker {
  static let concurrentDownloads = 4
  let directory: URL
  let downloader: any FileDownloading
  var resources: [URL: URL] = [:]

  mutating func resolve(_ url: URL) async throws -> (segments: [HLSSegment], audio: URL?) {
    var current = url
    var visited = Set<URL>()
    var audio: URL?
    for _ in 0..<8 {
      guard visited.insert(current).inserted else { throw HLSFailure.invalidPlaylist }
      let file = try await fetch(current, limit: HLSPlaylist.maximumManifestBytes)
      let input = try FileHandle(forReadingFrom: file)
      let data: Data
      do {
        data = try input.read(upToCount: Int(HLSPlaylist.maximumManifestBytes) + 1) ?? Data()
        try input.close()
      } catch {
        try? input.close()
        throw error
      }
      guard data.count <= HLSPlaylist.maximumManifestBytes,
        let text = String(data: data, encoding: .utf8)
      else {
        throw HLSFailure.invalidPlaylist
      }
      switch try HLSPlaylist.parse(text, base: current) {
      case .media(let segments): return (segments, audio)
      case .master(let variants, let renditions):
        guard let variant = variants.first else { throw HLSFailure.invalidPlaylist }
        if let group = variant.audioGroup {
          let matching = renditions.filter { $0.group == group }
          if let selected = matching.first(where: { $0.isDefault }) ?? matching.first {
            audio = selected.url
          }
        }
        current = variant.url
      }
    }
    throw HLSFailure.invalidPlaylist
  }

  mutating func fetch(_ url: URL, limit: Int64 = .max) async throws -> URL {
    try Task.checkCancellation()
    if let file = resources[url] { return file }
    let file = try await Self.download(
      url, directory: directory, downloader: downloader, limit: limit)
    resources[url] = file
    return file
  }

  private static func download(
    _ url: URL, directory: URL, downloader: any FileDownloading, limit: Int64 = .max
  ) async throws -> URL {
    let target = directory.appendingPathComponent(UUID().uuidString)
    let file: DownloadedFile
    do {
      file = try await downloader.download(url, to: target, maximumBytes: limit)
    } catch FileDownloadError.tooLarge where limit == HLSPlaylist.maximumManifestBytes {
      throw HLSFailure.invalidPlaylist
    }
    try Task.checkCancellation()
    return file.url
  }

  /// Downloads every distinct resource not fetched yet, at most `concurrentDownloads` at once.
  mutating func prefetch(_ urls: [URL]) async throws {
    var seen = Set(resources.keys)
    let missing = urls.filter { seen.insert($0).inserted }
    guard !missing.isEmpty else { return }
    let directory = directory
    let downloader = downloader
    try await withThrowingTaskGroup(of: (URL, URL).self) { group in
      var pending = missing.makeIterator()
      for _ in 0..<Self.concurrentDownloads {
        guard let url = pending.next() else { break }
        group.addTask {
          (url, try await Self.download(url, directory: directory, downloader: downloader))
        }
      }
      while let (url, file) = try await group.next() {
        resources[url] = file
        if let url = pending.next() {
          group.addTask {
            (url, try await Self.download(url, directory: directory, downloader: downloader))
          }
        }
      }
    }
  }

  mutating func assemble(_ segments: [HLSSegment]) async throws -> URL {
    guard let first = segments.first else { throw HLSFailure.invalidPlaylist }
    let ext =
      first.initialization == nil
      ? (first.resource.url.pathExtension.lowercased() == "aac" ? "aac" : "ts") : "mp4"
    let target = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
    guard FileManager.default.createFile(atPath: target.path, contents: nil) else {
      throw CocoaError(.fileWriteUnknown)
    }
    let output = try FileHandle(forWritingTo: target)
    defer { try? output.close() }
    try await prefetch(
      [first.initialization?.url].compactMap { $0 } + segments.map(\.resource.url))
    if let initialization = first.initialization {
      let file = try await fetch(initialization.url)
      try append(initialization, file: file, to: output)
    }
    for segment in segments {
      guard segment.initialization == first.initialization else {
        throw HLSFailure.unsupportedLayout
      }
      let file = try await fetch(segment.resource.url)
      try append(segment.resource, file: file, to: output)
    }
    return target
  }

  private func append(_ resource: HLSResource, file: URL, to output: FileHandle) throws {
    let input = try FileHandle(forReadingFrom: file)
    defer { try? input.close() }
    var remaining: Int64?
    if let range = resource.range {
      let size = try input.seekToEnd()
      guard UInt64(range.offset + range.length) <= size else { throw HLSFailure.invalidPlaylist }
      try input.seek(toOffset: UInt64(range.offset))
      remaining = range.length
    }
    while true {
      if let remaining, remaining <= 0 { break }
      try Task.checkCancellation()
      let count = Int(min(remaining ?? 1_048_576, 1_048_576))
      guard let bytes = try input.read(upToCount: count), !bytes.isEmpty else {
        if let remaining, remaining > 0 { throw HLSFailure.invalidPlaylist }
        break
      }
      try output.write(contentsOf: bytes)
      if let value = remaining { remaining = value - Int64(bytes.count) }
    }
  }
}
