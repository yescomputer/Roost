import CoreGraphics
import Foundation
import ImageIO
import RoostDomain
import RoostProtocol
import Testing
import UniformTypeIdentifiers

@testable import RoostMedia

struct MediaSavingTests {
  private func media(
    _ kind: MediaKind, preview: String? = nil, variants: [(String, String?, Int?)] = []
  ) throws -> Media {
    Media(
      id: .remote("fixture"), kind: kind,
      previewURL: try preview.map { try #require(URL(string: $0)) },
      alt: nil, width: nil, height: nil, durationMilliseconds: nil,
      variants: try variants.map {
        MediaVariant(url: try #require(URL(string: $0.0)), contentType: $0.1, bitrate: $0.2)
      })
  }
  private func directory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }
  private func image(_ type: UTType) throws -> Data {
    let context = try #require(
      unsafe CGContext(
        data: nil, width: 4, height: 3, bitsPerComponent: 8, bytesPerRow: 16,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let data = NSMutableData()
    let destination = try #require(
      CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
    #expect(CGImageDestinationFinalize(destination))
    return data as Data
  }

  @Test func test_MEDIA_01_savingUsesADirectFileWhilePlaybackMayStream() throws {
    // A photo is saved from its original-size variant.
    let photo = try MediaSavePlanner.plan(
      media(.image, preview: "https://pbs.twimg.com/media/fixture?format=jpg&name=small")
    ).get()
    #expect(photo.kind == .photo && photo.semanticKind == .image)
    #expect(photo.url.absoluteString == "https://pbs.twimg.com/media/fixture?format=jpg&name=orig")
    #expect(photo.maximumBytes == MediaSavePlanner.maximumImageBytes)
    // The best MP4 is saved even though the player would stream the playlist.
    let video = try media(
      .video,
      variants: [
        ("https://video.example.invalid/adaptive.m3u8", "application/x-mpegURL", nil),
        ("https://video.example.invalid/low.mp4", "video/mp4", 256_000),
        ("https://video.example.invalid/high.mp4", "video/mp4", 2_000_000),
      ])
    let saved = try MediaSavePlanner.plan(video).get()
    #expect(saved.url.lastPathComponent == "high.mp4" && saved.kind == .video)
    #expect(saved.maximumBytes == MediaSavePlanner.maximumVideoBytes)
    // A playlist is downloaded and exported through the HLS path.
    let streamed = try media(
      .video,
      variants: [("https://video.example.invalid/adaptive.m3u8", "application/x-mpegURL", nil)])
    #expect(try MediaSavePlanner.plan(streamed).get().container == .hls)
    #expect(try MediaSavePlanner.plan(media(.unknown("model"))) == .failure(.unsupportedMedia))
    #expect(try MediaSavePlanner.plan(media(.image)) == .failure(.unsupportedMedia))
  }

  @Test func test_MEDIA_05_aGifIsSavedAsItsMP4AndKeepsItsMeaning() throws {
    let gif = try media(
      .animatedGIF, variants: [("https://video.example.invalid/animation.mp4", "video/mp4", 0)])
    let plan = try MediaSavePlanner.plan(gif).get()
    #expect(plan.kind == .video && plan.semanticKind == .animatedGIF)
    #expect(plan.url.lastPathComponent == "animation.mp4")
  }

  @Test func explicitVideoSelectionMustBeACurrentDirectVariant() throws {
    let video = try media(
      .video,
      variants: [
        ("https://video.example.invalid/low.mp4", "video/mp4", 200_000),
        ("https://video.example.invalid/high.mp4", "video/mp4", 2_000_000),
        ("https://video.example.invalid/stream.m3u8", "application/x-mpegURL", nil),
      ])
    let low = try #require(URL(string: "https://video.example.invalid/low.mp4"))
    #expect(try MediaSavePlanner.plan(video, selection: .video(low)).get().url == low)
    #expect(
      MediaSavePlanner.videoOptions(video).map(\.variant.url.lastPathComponent) == [
        "high.mp4", "low.mp4", "stream.m3u8",
      ])
    for url in ["https://other.invalid/other.mp4", "https://other.invalid/stream.m3u8"] {
      #expect(
        MediaSavePlanner.plan(video, selection: .video(try #require(URL(string: url))))
          == .failure(.noDirectFile))
    }
  }

  @Test func filesAreJudgedByTheirBytesNotTheirNames() throws {
    let work = try directory()
    defer { try? FileManager.default.removeItem(at: work) }
    func write(_ data: Data) throws -> URL {
      let url = work.appendingPathComponent(UUID().uuidString)
      try data.write(to: url)
      return url
    }
    let mp4 = Data([0, 0, 0, 24]) + Data("ftypisom".utf8) + Data(count: 12)
    let checked = try MediaFileCheck.check(write(mp4), as: .video)
    #expect(checked.fileExtension == "mp4" && checked.url.lastPathComponent == "media.mp4")
    #expect(try Data(contentsOf: checked.url) == mp4)
    try FileManager.default.removeItem(at: checked.url)
    let quickTime = Data([0, 0, 0, 20]) + Data("ftypqt  ".utf8) + Data(count: 8)
    #expect(try MediaFileCheck.check(write(quickTime), as: .video).fileExtension == "mov")
    // A playlist or an error page is never saved as a video or a photo.
    let playlist = Data("#EXTM3U\n#EXT-X-VERSION:3\n".utf8)
    #expect(throws: MediaFileCheckError.notAVideo) {
      try MediaFileCheck.check(write(playlist), as: .video)
    }
    #expect(throws: MediaFileCheckError.notAnImage) {
      try MediaFileCheck.check(write(Data("<html>gone</html>".utf8)), as: .photo)
    }
    #expect(throws: MediaFileCheckError.notAVideo) {
      try MediaFileCheck.check(write(Data([0, 0])), as: .video)
    }
    let png = try MediaFileCheck.check(write(image(.png)), as: .photo)
    #expect(png.fileExtension == "png" && png.kind == .photo)
    try FileManager.default.removeItem(at: png.url)
    #expect(try MediaFileCheck.check(write(image(.jpeg)), as: .photo).fileExtension == "jpeg")
  }

  @Test func aWebPImageIsReencodedForPhotos() throws {
    let work = try directory()
    defer { try? FileManager.default.removeItem(at: work) }
    let source = work.appendingPathComponent("download")
    // A 1×1 lossless WebP; ImageIO decodes WebP but cannot write it to make one here.
    try #require(Data(base64Encoded: "UklGRhoAAABXRUJQVlA4TA0AAAAvAAAAEAcQERGIiP4HAA==")).write(
      to: source)
    let checked = try MediaFileCheck.check(source, as: .photo)
    #expect(checked.fileExtension == "jpg" && !FileManager.default.fileExists(atPath: source.path))
    let reread = try #require(CGImageSourceCreateWithURL(checked.url as CFURL, nil))
    #expect(CGImageSourceGetType(reread) as String? == UTType.jpeg.identifier)
  }
}
