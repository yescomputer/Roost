import CoreGraphics
import Foundation
import ImageIO
import RoostAppleBridges
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostNetworking
import RoostPlatform
import RoostProtocol
import Testing

private actor LeaseLibrary: PhotoLibrarySaving {
  private let starts = AsyncStream<URL>.makeStream()
  private var finish: CheckedContinuation<Void, Never>?
  private(set) var prompts = 0
  private var status: PhotoSaveAuthorization
  private let answer: PhotoSaveAuthorization
  private let fails: Bool
  init(
    status: PhotoSaveAuthorization = .allowed, answer: PhotoSaveAuthorization = .allowed,
    fails: Bool = false
  ) {
    self.status = status
    self.answer = answer
    self.fails = fails
  }
  func authorization() -> PhotoSaveAuthorization { status }
  func requestAuthorization() -> PhotoSaveAuthorization {
    prompts += 1
    status = answer
    return answer
  }
  func save(_ file: URL, as kind: MediaSaveKind) async throws {
    if fails { throw CocoaError(.fileWriteUnknown) }
    starts.continuation.yield(file)
    await withCheckedContinuation { finish = $0 }
  }
  func started() -> AsyncStream<URL> { starts.stream }
  func complete() {
    finish?.resume()
    finish = nil
  }
}
private struct LeaseFiles: FileDownloading {
  func download(_ url: URL, to destination: URL, maximumBytes: Int64) throws -> DownloadedFile {
    let data = Data([0, 0, 0, 24]) + Data("ftypisom".utf8) + Data(count: 12)
    try data.write(to: destination)
    return DownloadedFile(url: destination, byteCount: Int64(data.count), contentType: "video/mp4")
  }
}
struct PreparedMediaTests {
  @Test func generatedPNGPhotosRefusalsAndFailureCleanTheirFiles() async throws {
    for (status, answer, fails, expected) in [
      (
        PhotoSaveAuthorization.denied, PhotoSaveAuthorization.allowed, false,
        MediaSaveFailure.notAllowed
      ),
      (.restricted, .allowed, false, .restricted), (.notDetermined, .denied, false, .notAllowed),
      (.allowed, .allowed, true, .saveFailed),
    ] {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let library = LeaseLibrary(status: status, answer: answer, fails: fails)
      let saver = MediaSaver(downloader: LeaseFiles(), library: library, directory: root)
      await #expect(throws: expected) { try await saver.savePNG(png()) }
      #expect(await library.prompts == (status == .notDetermined ? 1 : 0))
      #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
  }
  private func png() throws -> Data {
    let context = try #require(
      unsafe CGContext(
        data: nil, width: 16, height: 12, bitsPerComponent: 8,
        bytesPerRow: 64, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 16, height: 12))
    let bytes = NSMutableData()
    let destination = try #require(
      CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
    #expect(CGImageDestinationFinalize(destination))
    return bytes as Data
  }

  @Test func generatedPNGSharingUsesIndependentLeasesAndNoPhotoPrompt() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = LeaseLibrary()
    let saver = MediaSaver(downloader: LeaseFiles(), library: library, directory: root)
    let bytes = try png()
    let first = try await saver.preparePNG(bytes)
    let second = try await saver.preparePNG(bytes)
    #expect(first.url != second.url && first.url.lastPathComponent == "Roost.png")
    #expect(try Data(contentsOf: first.url) == bytes && Data(contentsOf: second.url) == bytes)
    #expect(await library.prompts == 0)
    first.close()
    #expect(!FileManager.default.fileExists(atPath: first.url.path))
    #expect(FileManager.default.fileExists(atPath: second.url.path))
    second.close()
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  func cancellingPNGAfterPhotosSubmissionRetainsActualResultAndFileUntilCompletion() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = LeaseLibrary()
    var starts = await library.started().makeAsyncIterator()
    let saver = MediaSaver(downloader: LeaseFiles(), library: library, directory: root)
    let bytes = try png()
    let share = try await saver.preparePNG(bytes)
    let task = Task { try await saver.savePNG(bytes) }
    let file = try #require(await starts.next())
    task.cancel()
    #expect(FileManager.default.fileExists(atPath: file.path))
    share.close()
    #expect(FileManager.default.fileExists(atPath: file.path))
    await library.complete()
    #expect(try await task.value == MediaSaveResult(kind: .photo, semanticKind: .image))
    #expect(!FileManager.default.fileExists(atPath: file.path))
  }

  @Test func badPNGOwnerAndStorageFailuresLeaveNoDeliveredFile() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let saver = MediaSaver(downloader: LeaseFiles(), library: LeaseLibrary(), directory: root)
    for data in [Data("not a PNG".utf8), try png().prefix(30)] {
      await #expect(throws: MediaSaveFailure.invalidFile) { try await saver.preparePNG(data) }
    }
    await #expect(throws: MediaSaveFailure.tooLarge) { try await saver.preparePNG(Data()) }
    #expect(!FileManager.default.fileExists(atPath: root.path))
    let revoked = MediaSaver(downloader: LeaseFiles(), library: LeaseLibrary(), directory: root) {
      _ in throw OwnershipError.superseded
    }
    await #expect(throws: OwnershipError.superseded) {
      try await revoked.preparePNG(
        png(), owner: AccountRef(id: AccountID(userID: "owner"), sessionGeneration: 1))
    }
    try Data("occupied".utf8).write(to: root)
    await #expect(throws: MediaSaveFailure.saveFailed) { try await saver.preparePNG(png()) }
    #expect(try Data(contentsOf: root) == Data("occupied".utf8))
  }
  private var gif: Media {
    Media(
      id: .remote("synthetic"), kind: .animatedGIF, previewURL: nil, alt: nil, width: nil,
      height: nil, durationMilliseconds: nil,
      variants: [
        .init(
          url: URL(string: "https://example.invalid/file.mp4")!, contentType: "video/mp4",
          bitrate: nil)
      ])
  }
  @Test(.timeLimit(.minutes(1)))
  func cancellingAfterPhotosSubmissionKeepsFileAndRetainsExplicitSuccess() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = LeaseLibrary()
    var starts = await library.started().makeAsyncIterator()
    let saver = MediaSaver(downloader: LeaseFiles(), library: library, directory: root)
    let task = Task { try await saver.save(gif) }
    let file = try #require(await starts.next())
    task.cancel()
    #expect(FileManager.default.fileExists(atPath: file.path))
    await library.complete()
    #expect(try await task.value == MediaSaveResult(kind: .video, semanticKind: .animatedGIF))
    #expect(!FileManager.default.fileExists(atPath: file.path))
  }
  @Test func preparingAFileNeedsNoPhotosAndRetainsItUntilLeaseEnds() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let library = LeaseLibrary()
    let saver = MediaSaver(downloader: LeaseFiles(), library: library, directory: root)
    let file = try await saver.prepare(gif)
    #expect(await library.prompts == 0)
    #expect(
      file.url.pathExtension == "mp4" && FileManager.default.fileExists(atPath: file.url.path))
    file.close()
    file.close()
    #expect(!FileManager.default.fileExists(atPath: file.url.path))
  }
  @Test func changedOwnerRefusesPreparingBeforeAnyFileIsDelivered() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let saver = MediaSaver(downloader: LeaseFiles(), library: LeaseLibrary(), directory: root) {
      _ in throw OwnershipError.superseded
    }
    await #expect(throws: OwnershipError.superseded) {
      try await saver.prepare(
        gif, owner: AccountRef(id: AccountID(userID: "synthetic"), sessionGeneration: 1))
    }
    #expect(!FileManager.default.fileExists(atPath: root.path))
  }
}
