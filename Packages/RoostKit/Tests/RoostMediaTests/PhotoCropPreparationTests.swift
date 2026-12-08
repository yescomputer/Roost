import CoreGraphics
import Foundation
import ImageIO
import RoostDomain
import Testing
import UniformTypeIdentifiers

@testable import RoostMedia

struct PhotoCropPreparationTests {
  private func directory() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }
  private func makeImage(
    _ file: URL, type: UTType, orientation: Int = 1, width: Int = 128, height: Int = 64
  ) throws {
    let context = try #require(
      unsafe CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
    context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: type == .png ? 0.5 : 1))
    context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
    let image = try #require(context.makeImage())
    let destination = try #require(
      CGImageDestinationCreateWithURL(file as CFURL, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(
      destination, image,
      [
        kCGImagePropertyOrientation: orientation,
        kCGImagePropertyGPSDictionary: [
          kCGImagePropertyGPSLatitude: 1.0, kCGImagePropertyGPSLatitudeRef: "N",
        ],
        kCGImagePropertyExifDictionary: [
          kCGImagePropertyExifDateTimeOriginal: "2000:01:01 00:00:00"
        ],
      ] as CFDictionary)
    try #require(CGImageDestinationFinalize(destination))
  }
  private func sample(_ image: CGImage) throws -> [UInt8] {
    let context = try #require(
      unsafe CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    let pixels = try unsafe #require(context.data).assumingMemoryBound(to: UInt8.self)
    return unsafe Array(UnsafeBufferPointer(start: pixels, count: 4))
  }
  @Test(arguments: Array(1...8), [UTType.png, .jpeg, .heic])
  func selectedUprightPixelsAcrossAllOrientationsKeepTheOriginalAndRemoveMetadata(
    orientation: Int, type: UTType
  ) throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("original")
    try makeImage(source, type: type, orientation: orientation)
    let bytes = try Data(contentsOf: source)
    let mime = type == .png ? "image/png" : type == .jpeg ? "image/jpeg" : "image/heic"
    let info = try PhotoUploadPreparation.inspectForEditing(source, mediaType: mime)
    #expect(
      info.width == (orientation >= 5 ? 64 : 128) && info.height == (orientation >= 5 ? 128 : 64))
    let crop = MediaPhotoCrop(
      x: 0, y: 0, width: 0.25, height: 0.25, sourceWidth: info.width, sourceHeight: info.height,
      sourceOrientation: info.orientation)
    let edit = DraftMediaEdit(sourceSHA256: info.sha256, operation: .photoCrop(crop))
    let output = try PhotoUploadPreparation.prepare(
      source, mediaType: mime, directory: root.appendingPathComponent("prepared"), edit: edit)
    let decoded = try #require(CGImageSourceCreateWithURL(output.file as CFURL, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(decoded, 0, nil))
    #expect(image.width == info.width / 4 && image.height == info.height / 4)
    let pixel = try sample(image)
    #expect((pixel[0] > pixel[2]) == [1, 4, 5, 6].contains(orientation))
    let properties =
      try #require(CGImageSourceCopyPropertiesAtIndex(decoded, 0, nil)) as NSDictionary
    #expect(properties[kCGImagePropertyGPSDictionary] == nil)
    #expect(
      (properties[kCGImagePropertyExifDictionary] as? NSDictionary)?[
        kCGImagePropertyExifDateTimeOriginal] == nil)
    #expect((properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
    if type == .png && ![1, 4, 5, 6].contains(orientation) {
      #expect(pixel[3] >= 120 && pixel[3] <= 135)
    }
    #expect(try Data(contentsOf: source) == bytes)
    let again = try PhotoUploadPreparation.prepare(
      source, mediaType: mime, directory: root.appendingPathComponent("again"), edit: edit)
    #expect(try Data(contentsOf: output.file) == Data(contentsOf: again.file))
  }
  @Test func sourceMismatchInvalidBoundsStorageCancellationAndSinglePixelAreHandledLocally()
    async throws
  {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("original.png")
    try makeImage(source, type: .png)
    let info = try PhotoUploadPreparation.inspectForEditing(source, mediaType: "image/png")
    let crop = MediaPhotoCrop(
      x: 0.5, y: 0, width: 0.5, height: 1, sourceWidth: info.width, sourceHeight: info.height,
      sourceOrientation: info.orientation)
    let valid = DraftMediaEdit(sourceSHA256: info.sha256, operation: .photoCrop(crop))
    let output = root.appendingPathComponent("output")
    #expect(throws: MediaEditError.sourceChanged) {
      try PhotoUploadPreparation.prepare(
        source, mediaType: "image/png", directory: output,
        edit: DraftMediaEdit(
          sourceSHA256: String(repeating: "0", count: 64), operation: .photoCrop(crop)))
    }
    #expect(throws: MediaEditError.invalidSelection) {
      try PhotoUploadPreparation.prepare(
        source, mediaType: "image/png", directory: output,
        edit: DraftMediaEdit(
          sourceSHA256: info.sha256,
          operation: .photoCrop(
            MediaPhotoCrop(
              x: 0.9, y: 0, width: 0.5, height: 1, sourceWidth: 128, sourceHeight: 64,
              sourceOrientation: 1))))
    }
    #expect(throws: PhotoPreparationError.unreadableImage) {
      try PhotoUploadPreparation.inspectForEditing(source, mediaType: "image/jpeg")
    }
    try Data([1]).write(to: output)
    #expect(throws: PhotoPreparationError.storageFailed) {
      try PhotoUploadPreparation.prepare(
        source, mediaType: "image/png", directory: output, edit: valid)
    }
    let task = Task {
      unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
      return try PhotoUploadPreparation.prepare(
        source, mediaType: "image/png", directory: root.appendingPathComponent("cancelled"),
        edit: valid)
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("cancelled").path))
    let one = root.appendingPathComponent("one.png")
    try makeImage(one, type: .png, width: 1, height: 1)
    let single = try PhotoUploadPreparation.inspectForEditing(one, mediaType: "image/png")
    let result = try PhotoUploadPreparation.prepare(
      one, mediaType: "image/png", directory: root.appendingPathComponent("single"),
      edit: DraftMediaEdit(
        sourceSHA256: single.sha256,
        operation: .photoCrop(
          MediaPhotoCrop(
            x: 0, y: 0, width: 1, height: 1, sourceWidth: 1, sourceHeight: 1, sourceOrientation: 1))
      ))
    #expect(result.file != one && result.mediaType == "image/png")
  }
  @Test(arguments: [ProfileImageSlot.avatar, .banner])
  func profileCropsHaveTheirOwnAspectAndStripMetadataWithoutChangingTheSource(
    _ slot: ProfileImageSlot
  ) throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("source.png")
    try makeImage(file, type: .png, width: 1200, height: 400)
    let original = try Data(contentsOf: file)
    let source = try PhotoUploadPreparation.inspectForEditing(file, mediaType: "image/png")
    let crop = try ProfilePhotoPreparation.crop(
      source, slot: slot, horizontal: 0.5, vertical: 0.5, zoom: 1)
    #expect(crop.isValid)
    let output = try ProfilePhotoPreparation.prepare(
      file, mediaType: "image/png", source: source,
      crop: crop, directory: root.appendingPathComponent("prepared"), slot: slot)
    let decoded = try #require(CGImageSourceCreateWithURL(output as CFURL, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(decoded, 0, nil))
    #expect(slot == .avatar ? image.width == image.height : image.width == image.height * 3)
    let properties =
      try #require(CGImageSourceCopyPropertiesAtIndex(decoded, 0, nil)) as NSDictionary
    #expect(properties[kCGImagePropertyGPSDictionary] == nil)
    let exif = properties[kCGImagePropertyExifDictionary] as? NSDictionary
    #expect(exif?[kCGImagePropertyExifDateTimeOriginal] == nil)
    #expect(try Data(contentsOf: file) == original)
    try ProfilePhotoPreparation.validate(output, slot: slot)
    #expect(throws: MediaEditError.invalidSelection) {
      try ProfilePhotoPreparation.crop(source, slot: slot, horizontal: .nan, vertical: 0.5, zoom: 1)
    }
  }
  @Test func tinyBannerIsRejectedLocallyBeforeAnUpload() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("tiny.png")
    try makeImage(file, type: .png, width: 48, height: 16)
    try ProfilePhotoPreparation.validate(file, slot: .avatar)
    #expect(throws: PhotoPreparationError.unreadableImage) {
      try ProfilePhotoPreparation.validate(file, slot: .banner)
    }
  }

}
