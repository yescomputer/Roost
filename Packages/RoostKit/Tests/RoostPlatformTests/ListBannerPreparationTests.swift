import Foundation
import ImageIO
import RoostDomain
import RoostMedia
import Testing
import UniformTypeIdentifiers

struct ListBannerPreparationTests {
  @Test(arguments: [UTType.png, .jpeg])
  func croppingProducesBoundedFreshPixelsAndPreservesTheSource(_ type: UTType) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appendingPathComponent("SYNTHETIC-source." + (type == .png ? "png" : "jpg"))
    try SyntheticPhotoFixture.write(to: file, type: type, width: 1800, height: 1000, metadata: true)
    let original = try Data(contentsOf: file)
    let mediaType = type == .png ? "image/png" : "image/jpeg"
    let source = try PhotoUploadPreparation.inspectForEditing(file, mediaType: mediaType)
    let crop = try ProfilePhotoPreparation.crop(
      source, slot: .banner, horizontal: 0.8, vertical: 0.2, zoom: 1.2)
    let preparedRoot = root.appendingPathComponent("prepared")
    let output = try ListBannerPreparation.prepare(
      file, mediaType: mediaType, source: source, crop: crop, directory: preparedRoot)
    try ListBannerPreparation.validate(output)
    let image = try #require(CGImageSourceCreateWithURL(output as CFURL, nil))
    let properties = try #require(CGImageSourceCopyPropertiesAtIndex(image, 0, nil)) as NSDictionary
    let width = try #require(properties[kCGImagePropertyPixelWidth] as? Int)
    let height = try #require(properties[kCGImagePropertyPixelHeight] as? Int)
    #expect(width == height * 3 && width <= 1200 && height <= 400)
    #expect(CGImageSourceGetType(image) as String? == UTType.png.identifier)
    #expect(CGImageSourceGetCount(image) == 1)
    #expect(properties[kCGImagePropertyGPSDictionary] == nil)
    #expect(
      (properties[kCGImagePropertyExifDictionary] as? NSDictionary)?[
        kCGImagePropertyExifDateTimeOriginal] == nil)
    #expect(try Data(contentsOf: file) == original)
    let remaining = try FileManager.default.contentsOfDirectory(
      at: preparedRoot, includingPropertiesForKeys: nil)
    #expect(remaining.map(\.lastPathComponent) == [output.lastPathComponent])
  }
  @Test(arguments: ["wrong-ratio", "metadata", "oversize", "unreadable"])
  func unpreparedMaterialIsRejectedBeforeUpload(_ mode: String) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appendingPathComponent("SYNTHETIC-invalid.png")
    if mode == "unreadable" {
      try Data("SYNTHETIC not an image".utf8).write(to: file)
    } else {
      try SyntheticPhotoFixture.write(
        to: file, width: mode == "oversize" ? 1500 : 600,
        height: mode == "wrong-ratio" ? 300 : mode == "oversize" ? 500 : 200,
        metadata: mode == "metadata")
    }
    #expect(throws: (any Error).self) { try ListBannerPreparation.validate(file) }
  }
}
