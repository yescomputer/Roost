import Foundation
import RoostAppleBridges
import RoostDomain
import RoostMedia
import RoostNetworking
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import Synchronization
import Testing

@testable import RoostSynthetic

private final class ScriptedLibrary: PhotoLibrarySaving, Sendable {
  private struct State {
    var status: PhotoSaveAuthorization
    var answer: PhotoSaveAuthorization
    var requests = 0
    var saved: [(String, MediaSaveKind)] = []
    var fails = false
  }
  private let state: Mutex<State>
  init(
    status: PhotoSaveAuthorization, answer: PhotoSaveAuthorization = .allowed, fails: Bool = false
  ) {
    state = Mutex(State(status: status, answer: answer, fails: fails))
  }
  var requests: Int { state.withLock { $0.requests } }
  var saved: [(String, MediaSaveKind)] { state.withLock { $0.saved } }
  func authorization() async -> PhotoSaveAuthorization { state.withLock { $0.status } }
  func requestAuthorization() async -> PhotoSaveAuthorization {
    state.withLock {
      $0.requests += 1
      $0.status = $0.answer
      return $0.answer
    }
  }
  func save(_ file: URL, as kind: MediaSaveKind) async throws {
    // The file must still exist while Photos takes it.
    let exists = FileManager.default.fileExists(atPath: file.path)
    try state.withLock {
      if $0.fails || !exists { throw CocoaError(.fileWriteUnknown) }
      $0.saved.append((file.lastPathComponent, kind))
    }
  }
}

private final class ScriptedFiles: FileDownloading, Sendable {
  enum Answer: Sendable {
    case body(Data)
    case failure(any Error & Sendable)
    case hold
  }
  let answer: Answer
  let entered = TestEvents<Void>()
  private let suspension = TestSuspension()
  let requests = Mutex<[URL]>([])
  init(answer: Answer) { self.answer = answer }
  func download(_ url: URL, to destination: URL, maximumBytes: Int64) async throws
    -> DownloadedFile
  {
    requests.withLock { $0.append(url) }
    switch answer {
    case .body(let data):
      try data.write(to: destination)
      return DownloadedFile(url: destination, byteCount: Int64(data.count), contentType: nil)
    case .failure(let error): throw error
    case .hold:
      try Data().write(to: destination)
      entered.send(())
      try await suspension.wait()
      throw CancellationError()
    }
  }
}

struct MediaSaverTests {
  private let mp4 = Data([0, 0, 0, 24]) + Data("ftypisom".utf8) + Data(count: 12)
  private let png = Data(
    base64Encoded:
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
  )!
  private func directory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
  }
  private func media(_ kind: MediaKind, variants: [(String, String)] = []) throws -> Media {
    Media(
      id: .remote("fixture"), kind: kind,
      previewURL: URL(string: "https://pbs.twimg.com/media/fixture?format=png&name=small"),
      alt: nil, width: nil, height: nil, durationMilliseconds: nil,
      variants: try variants.map {
        MediaVariant(url: try #require(URL(string: $0.0)), contentType: $0.1, bitrate: nil)
      }, allowDownload: true)
  }
  private var gif: Media {
    get throws {
      try media(.animatedGIF, variants: [("https://video.example.invalid/a.mp4", "video/mp4")])
    }
  }
  private func leftovers(_ directory: URL) -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
  }

  #if DEBUG
    @Test func systemPhotosSampleUsesTheCompleteBoundedLocalClipAndNeverFallsBack() async throws {
      let root = directory()
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }
      let clip = try #require(
        Bundle.module.url(
          forResource: "video", withExtension: "mp4", subdirectory: "Fixtures/MediaUpload"))
      let body = try Data(contentsOf: clip)
      let files = SyntheticMediaFiles(videoFile: clip)
      let source = URL(string: "https://roost-synthetic.invalid/media/700035.mp4")!
      let destination = root.appendingPathComponent("download")
      let saved = try await files.download(
        source, to: destination, maximumBytes: Int64(body.count))
      #expect(try Data(contentsOf: saved.url) == body)
      #expect(body.count > 24 && saved.byteCount == body.count)
      try FileManager.default.removeItem(at: destination)
      await #expect(throws: FileDownloadError.tooLarge) {
        try await files.download(source, to: destination, maximumBytes: Int64(body.count - 1))
      }
      #expect(!FileManager.default.fileExists(atPath: destination.path))
      await #expect(throws: URLError(.cannotFindHost)) {
        try await files.download(
          URL(string: "https://example.com/a.mp4")!, to: destination, maximumBytes: 1_048_576)
      }
      let missing = SyntheticMediaFiles(videoFile: root.appendingPathComponent("missing.mp4"))
      await #expect(throws: (any Error).self) {
        try await missing.download(source, to: destination, maximumBytes: 1_048_576)
      }
      #expect(!FileManager.default.fileExists(atPath: destination.path))
    }
  #endif

  @Test func aSaveAsksOnceDownloadsWithoutKeepingFilesAndAddsTheCheckedFile() async throws {
    let root = directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let library = ScriptedLibrary(status: .notDetermined)
    let files = ScriptedFiles(answer: .body(mp4))
    let saver = MediaSaver(downloader: files, library: library, directory: root)
    let result = try await saver.save(try gif)
    #expect(result == MediaSaveResult(kind: .video, semanticKind: .animatedGIF))
    #expect(library.requests == 1)
    #expect(library.saved.map(\.0) == ["media.mp4"] && library.saved.map(\.1) == [.video])
    #expect(files.requests.withLock { $0.map(\.lastPathComponent) } == ["a.mp4"])
    #expect(leftovers(root).isEmpty)
    // Once allowed, the next save does not ask again.
    let photos = MediaSaver(
      downloader: ScriptedFiles(answer: .body(png)), library: library, directory: root)
    #expect(try await photos.save(try media(.image)).kind == .photo)
    #expect(library.requests == 1 && library.saved.last?.0 == "media.png")
    #expect(leftovers(root).isEmpty)
  }

  @Test func refusalsStopBeforeAnythingIsDownloaded() async throws {
    let root = directory()
    defer { try? FileManager.default.removeItem(at: root) }
    for (status, answer, expected) in [
      (PhotoSaveAuthorization.denied, PhotoSaveAuthorization.allowed, MediaSaveFailure.notAllowed),
      (.restricted, .allowed, .restricted), (.notDetermined, .denied, .notAllowed),
    ] {
      let library = ScriptedLibrary(status: status, answer: answer)
      let files = ScriptedFiles(answer: .body(mp4))
      let saver = MediaSaver(downloader: files, library: library, directory: root)
      await #expect(throws: expected) { try await saver.save(try gif) }
      // A refusal already on record is never asked again; only an undecided one is.
      #expect(library.requests == (status == .notDetermined ? 1 : 0))
      #expect(files.requests.withLock { $0.isEmpty } && library.saved.isEmpty)
    }
    // Nothing to keep: no prompt, no download.
    let library = ScriptedLibrary(status: .notDetermined)
    let files = ScriptedFiles(answer: .body(mp4))
    let saver = MediaSaver(downloader: files, library: library, directory: root)
    await #expect(throws: MediaSaveFailure.noDirectFile) {
      try await saver.save(
        try media(
          .video, variants: [("https://video.example.invalid/a.mpd", "application/dash+xml")]))
    }
    await #expect(throws: MediaSaveFailure.unsupported) {
      try await saver.save(try media(.unknown("model")))
    }
    #expect(library.requests == 0 && files.requests.withLock { $0.isEmpty })
  }

  @Test func downloadAndCheckFailuresSaveNothingAndLeaveNoFiles() async throws {
    let root = directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let cases: [(ScriptedFiles.Answer, MediaSaveFailure)] = [
      (.failure(URLError(.notConnectedToInternet)), .offline),
      (.failure(URLError(.cannotFindHost)), .offline),
      (.failure(FileDownloadError.tooLarge), .tooLarge),
      (.failure(FileDownloadError.http(404)), .downloadFailed),
      (.failure(URLError(.timedOut)), .downloadFailed),
      // A playlist saved under a video URL is refused by its bytes.
      (.body(Data("#EXTM3U\n".utf8)), .invalidFile),
    ]
    for (answer, expected) in cases {
      let library = ScriptedLibrary(status: .allowed)
      let saver = MediaSaver(
        downloader: ScriptedFiles(answer: answer), library: library, directory: root)
      await #expect(throws: expected) { try await saver.save(try gif) }
      #expect(library.saved.isEmpty && leftovers(root).isEmpty)
    }
    let failing = MediaSaver(
      downloader: ScriptedFiles(answer: .body(mp4)),
      library: ScriptedLibrary(status: .allowed, fails: true), directory: root)
    await #expect(throws: MediaSaveFailure.saveFailed) { try await failing.save(try gif) }
    #expect(leftovers(root).isEmpty)
  }

  @Test(.timeLimit(.minutes(1))) func cancellingASaveRemovesItsFiles() async throws {
    let root = directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let library = ScriptedLibrary(status: .allowed)
    let downloader = ScriptedFiles(answer: .hold)
    let saver = MediaSaver(
      downloader: downloader, library: library, directory: root)
    let media = try gif
    let save = Task { try await saver.save(media) }
    _ = try await downloader.entered.next()
    #expect(!leftovers(root).isEmpty)
    save.cancel()
    await #expect(throws: CancellationError.self) { try await save.value }
    #expect(leftovers(root).isEmpty && library.saved.isEmpty)
  }
}
