import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import RoostMedia

struct PhotoUploadPreparationTests {
  private func directory() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }

  private func image(
    at file: URL, type: UTType = .heic, width: Int = 64, height: Int = 32, orientation: Int = 1,
    alpha: CGFloat = 1
  ) throws {
    let context = try #require(
      unsafe CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: alpha))
    context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
    context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
    context.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: height))
    let destination = try #require(
      CGImageDestinationCreateWithURL(file as CFURL, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(
      destination, try #require(context.makeImage()),
      [
        kCGImagePropertyOrientation: orientation,
        kCGImagePropertyGPSDictionary: [
          kCGImagePropertyGPSLatitude: 1.0, kCGImagePropertyGPSLatitudeRef: "N",
        ],
        kCGImagePropertyExifDictionary: [
          kCGImagePropertyExifDateTimeOriginal: "2000:01:01 00:00:00",
          kCGImagePropertyExifUserComment: "Synthetic private capture note",
        ],
        kCGImagePropertyTIFFDictionary: [
          kCGImagePropertyTIFFMake: "Synthetic private camera"
        ],
        kCGImagePropertyIPTCDictionary: [
          kCGImagePropertyIPTCCity: "Synthetic private city"
        ],
      ] as CFDictionary)
    try #require(CGImageDestinationFinalize(destination))
  }

  @Test(arguments: [UTType.png, .jpeg, .heic])
  func choiceImagesBecomeBoundedPNGWithoutMetadata(type: UTType) throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let sourceFile = root.appendingPathComponent("choice.bin")
    try image(at: sourceFile, type: type, width: 1600, height: 800, orientation: 6)
    let original = try Data(contentsOf: sourceFile)
    let output = try ChoiceImageUploadPreparation.prepare(
      sourceFile,
      mediaType: type == .png ? "image/png" : type == .jpeg ? "image/jpeg" : "image/heic",
      directory: root.appendingPathComponent("prepared"))
    let source = try #require(CGImageSourceCreateWithURL(output.file as CFURL, nil))
    #expect(CGImageSourceGetType(source) as String? == UTType.png.identifier)
    let pixels = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(max(pixels.width, pixels.height) <= 1254)
    let properties =
      try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil)) as NSDictionary
    #expect(properties[kCGImagePropertyGPSDictionary] == nil)
    #expect(
      (properties[kCGImagePropertyExifDictionary] as? NSDictionary)?[
        kCGImagePropertyExifDateTimeOriginal] == nil)
    #expect(output.byteCount <= 5_000_000)
    #expect(try Data(contentsOf: sourceFile) == original)
    let again = try ChoiceImageUploadPreparation.prepare(
      sourceFile,
      mediaType: type == .png ? "image/png" : type == .jpeg ? "image/jpeg" : "image/heic",
      directory: root.appendingPathComponent("prepared"))
    #expect(again.sha256 == output.sha256 && again.byteCount == output.byteCount)
  }

  /// A HEIC container with several images (spatial photos, depth or gain maps) prepares its
  /// primary picture instead of failing.
  @Test func multiImageHEICPreparesItsPrimaryPicture() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("spatial.heic")
    let primary = root.appendingPathComponent("primary.heic")
    try image(at: primary, width: 64, height: 32)
    let source = try #require(CGImageSourceCreateWithURL(primary as CFURL, nil))
    let raster = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let destination = try #require(
      CGImageDestinationCreateWithURL(file as CFURL, UTType.heic.identifier as CFString, 2, nil))
    CGImageDestinationAddImage(destination, raster, nil)
    CGImageDestinationAddImage(destination, raster, nil)
    try #require(CGImageDestinationFinalize(destination))
    let written = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
    try #require(CGImageSourceGetCount(written) == 2)
    let prepared = try PhotoUploadPreparation.prepare(
      file, mediaType: "image/heic", directory: root.appendingPathComponent("prepared"))
    #expect(prepared.mediaType == "image/jpeg")
    let output = try #require(CGImageSourceCreateWithURL(prepared.file as CFURL, nil))
    #expect(CGImageSourceGetCount(output) == 1)
    let choice = try ChoiceImageUploadPreparation.prepare(
      file, mediaType: "image/heic", directory: root.appendingPathComponent("choice"))
    #expect(FileManager.default.fileExists(atPath: choice.file.path))
  }

  @Test func animatedOrMislabeledChoicesAreRejected() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let context = try #require(
      unsafe CGContext(
        data: nil, width: 8, height: 8, bitsPerComponent: 8,
        bytesPerRow: 32, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let raster = try #require(context.makeImage())
    for type in [UTType.gif, .png] {
      let file = root.appendingPathComponent(UUID().uuidString)
      let destination = try #require(
        CGImageDestinationCreateWithURL(file as CFURL, type.identifier as CFString, 2, nil))
      CGImageDestinationAddImage(destination, raster, nil)
      CGImageDestinationAddImage(destination, raster, nil)
      try #require(CGImageDestinationFinalize(destination))
      #expect(throws: PhotoPreparationError.unreadableImage) {
        try ChoiceImageUploadPreparation.prepare(file, mediaType: "image/png", directory: root)
      }
    }
  }

  @Test(arguments: Array(1...8))
  func heicBecomesAnUprightJPEGWithoutSourceMetadata(orientation: Int) throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    // Its extension is irrelevant: the MIME selects conversion, ImageIO checks the bytes.
    let original = root.appendingPathComponent("picked.bin")
    try image(at: original, orientation: orientation)
    let bytes = try Data(contentsOf: original)
    let prepared = try PhotoUploadPreparation.prepare(
      original, mediaType: "image/heic", directory: root.appendingPathComponent("prepared"))
    #expect(prepared.file != original && prepared.mediaType == "image/jpeg")
    let source = try #require(CGImageSourceCreateWithURL(prepared.file as CFURL, nil))
    #expect(CGImageSourceGetType(source) as String? == UTType.jpeg.identifier)
    let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(decoded.width == (orientation >= 5 ? 32 : 64))
    #expect(decoded.height == (orientation >= 5 ? 64 : 32))
    let raster = try #require(
      unsafe CGContext(
        data: nil, width: decoded.width, height: decoded.height, bitsPerComponent: 8,
        bytesPerRow: decoded.width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    raster.draw(decoded, in: CGRect(x: 0, y: 0, width: decoded.width, height: decoded.height))
    let pixels = try unsafe #require(raster.data).assumingMemoryBound(to: UInt8.self)
    let sample = ((decoded.height / 4) * decoded.width + decoded.width / 4) * 4
    // The red left half becomes the top half for transpose/clockwise orientations; horizontal
    // mirroring, 180 degrees, transverse and anticlockwise put blue at this sample instead.
    let redAtSample = unsafe pixels[sample] > pixels[sample + 2]
    #expect(redAtSample == [1, 4, 5, 6].contains(orientation))
    let properties =
      try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil)) as NSDictionary
    #expect(properties[kCGImagePropertyGPSDictionary] == nil)
    let exif = properties[kCGImagePropertyExifDictionary] as? NSDictionary
    #expect(exif?[kCGImagePropertyExifDateTimeOriginal] == nil)
    #expect((properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
    #expect(try Data(contentsOf: original) == bytes)
  }

  @Test func largeHEIFPhotosAreDownsampledBeforeDecoding() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("large.heic")
    try image(at: file, width: 6144, height: 32)
    // HEIF is also a supported source declaration for this HEIC-encoded container.
    let prepared = try PhotoUploadPreparation.prepare(
      file, mediaType: "image/heif", directory: root.appendingPathComponent("prepared"))
    let source = try #require(CGImageSourceCreateWithURL(prepared.file as CFURL, nil))
    let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(decoded.width == PhotoUploadPreparation.maximumPixelSize)
    #expect(decoded.height > 0 && decoded.height < 32)
  }

  @Test func unsupportedBytesAndFalseDeclarationsDoNotBecomePhotos() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("claimed.heic")
    let output = root.appendingPathComponent("prepared")
    for bytes in [Data(), Data("<html>not a photo</html>".utf8), Data([0, 0, 0, 24])] {
      try bytes.write(to: file)
      #expect(throws: PhotoPreparationError.unreadableImage) {
        try PhotoUploadPreparation.prepare(file, mediaType: "image/heic", directory: output)
      }
    }
    try image(at: file, type: .png)
    #expect(throws: PhotoPreparationError.unreadableImage) {
      try PhotoUploadPreparation.prepare(file, mediaType: "image/heic", directory: output)
    }
    #expect(!FileManager.default.fileExists(atPath: output.path))
    #expect(throws: PhotoPreparationError.unreadableImage) {
      try PhotoUploadPreparation.prepare(
        root.appendingPathComponent("missing.heic"), mediaType: "image/heic", directory: output)
    }
  }

  @Test(arguments: [UTType.png, .jpeg], Array(1...8))
  func staticUploadsRemoveCaptureMetadataAndKeepPixelsAndOrientation(type: UTType, orientation: Int)
    throws
  {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("picked.bin")
    try image(at: file, type: type, orientation: orientation, alpha: 0.5)
    let original = try Data(contentsOf: file)
    let mediaType = type == .png ? "image/png" : "image/jpeg"
    let prepared = try PhotoUploadPreparation.prepare(
      file, mediaType: mediaType, directory: root.appendingPathComponent("prepared"))
    #expect(prepared.file != file && prepared.mediaType == mediaType)
    let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
    let output = try #require(CGImageSourceCreateWithURL(prepared.file as CFURL, nil))
    #expect(CGImageSourceGetType(output) as String? == type.identifier)
    let properties =
      try #require(CGImageSourceCopyPropertiesAtIndex(output, 0, nil)) as NSDictionary
    #expect(properties[kCGImagePropertyGPSDictionary] == nil)
    let exif = properties[kCGImagePropertyExifDictionary] as? NSDictionary
    #expect(exif?[kCGImagePropertyExifDateTimeOriginal] == nil)
    #expect(exif?[kCGImagePropertyExifUserComment] == nil)
    #expect(
      (properties[kCGImagePropertyTIFFDictionary] as? NSDictionary)?[kCGImagePropertyTIFFMake]
        == nil)
    #expect(
      (properties[kCGImagePropertyIPTCDictionary] as? NSDictionary)?[kCGImagePropertyIPTCCity]
        == nil)
    #expect((properties[kCGImagePropertyOrientation] as? Int ?? 1) == orientation)
    func pixels(_ source: CGImageSource) throws -> Data {
      let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
      #expect(image.width == 64 && image.height == 32)
      let context = try #require(
        unsafe CGContext(
          data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
          bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
      context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
      return unsafe Data(bytes: try #require(context.data), count: image.width * image.height * 4)
    }
    #expect(try pixels(source) == pixels(output))
    let again = try PhotoUploadPreparation.prepare(
      file, mediaType: mediaType, directory: root.appendingPathComponent("prepared"))
    #expect(try Data(contentsOf: again.file) == Data(contentsOf: prepared.file))
    #expect(try Data(contentsOf: file) == original)
  }

  @Test func mislabeledStaticImagesAndAnimationsAreRejectedBeforeCreatingOutput() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("claimed.jpg")
    let output = root.appendingPathComponent("prepared")
    try image(at: file, type: .png)
    #expect(throws: PhotoPreparationError.unreadableImage) {
      try PhotoUploadPreparation.prepare(file, mediaType: "image/jpeg", directory: output)
    }
    for mediaType in ["image/png", "image/jpeg", "image/gif", "application/octet-stream"] {
      try Data("damaged image".utf8).write(to: file)
      #expect(throws: PhotoPreparationError.unreadableImage) {
        try PhotoUploadPreparation.prepare(file, mediaType: mediaType, directory: output)
      }
    }
    let animated = root.appendingPathComponent("animated.png")
    try image(at: file, type: .png)
    let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let destination = try #require(
      CGImageDestinationCreateWithURL(
        animated as CFURL, UTType.png.identifier as CFString, 2, nil))
    CGImageDestinationAddImage(destination, image, nil)
    CGImageDestinationAddImage(destination, image, nil)
    try #require(CGImageDestinationFinalize(destination))
    #expect(throws: PhotoPreparationError.unreadableImage) {
      try PhotoUploadPreparation.prepare(animated, mediaType: "image/png", directory: output)
    }
    #expect(!FileManager.default.fileExists(atPath: output.path))
  }

  @Test(arguments: [UTType.png, .jpeg])
  func customXMPPropertiesAreRemovedInsteadOfMergingMetadata(type: UTType) throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let base = root.appendingPathComponent("base.bin")
    try image(at: base, type: type)
    let source = try #require(CGImageSourceCreateWithURL(base as CFURL, nil))
    let metadata = try #require(CGImageSourceCopyMetadataAtIndex(source, 0, nil))
    let edited = try #require(CGImageMetadataCreateMutableCopy(metadata))
    // Called outside `#require`: its expansion would capture these functions, whose error
    // out-pointer parameters have unsafe types, as values.
    let registered = CGImageMetadataRegisterNamespaceForPrefix(
      edited, "https://roost.invalid/synthetic/" as CFString, "private" as CFString, nil)
    try #require(registered)
    let located = CGImageMetadataSetValueWithPath(
      edited, nil, "private:Location" as CFString, "Synthetic private location" as CFString)
    try #require(located)
    let original = root.appendingPathComponent("original.bin")
    let destination = try #require(
      CGImageDestinationCreateWithURL(
        original as CFURL, type.identifier as CFString, 1, nil))
    let copied = CGImageDestinationCopyImageSource(
      destination, source, [kCGImageDestinationMetadata: edited] as CFDictionary, nil)
    try #require(copied)
    let input = try #require(CGImageSourceCreateWithURL(original as CFURL, nil))
    let inputMetadata = try #require(CGImageSourceCopyMetadataAtIndex(input, 0, nil))
    #expect(
      CGImageMetadataCopyStringValueWithPath(inputMetadata, nil, "private:Location" as CFString)
        != nil)
    let prepared = try PhotoUploadPreparation.prepare(
      original, mediaType: type == .png ? "image/png" : "image/jpeg", directory: root)
    let output = try #require(CGImageSourceCreateWithURL(prepared.file as CFURL, nil))
    if let metadata = CGImageSourceCopyMetadataAtIndex(output, 0, nil) {
      #expect(
        CGImageMetadataCopyStringValueWithPath(metadata, nil, "private:Location" as CFString) == nil
      )
    }
  }

  @Test func largePNGPreparationBoundsDecodingAndKeepsItsRotationTag() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("large.png")
    try image(at: file, type: .png, width: 6144, height: 32, orientation: 6, alpha: 0.5)
    let prepared = try PhotoUploadPreparation.prepare(file, mediaType: "image/png", directory: root)
    let source = try #require(CGImageSourceCreateWithURL(prepared.file as CFURL, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(image.width == PhotoUploadPreparation.maximumPixelSize && image.height < 32)
    #expect(image.alphaInfo != .none)
    let properties =
      try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil)) as NSDictionary
    #expect(properties[kCGImagePropertyOrientation] as? Int == 6)
    #expect(properties[kCGImagePropertyGPSDictionary] == nil)
  }

  @Test func cancellationCreatesNoPreparationAndPreservesTheOriginal() async throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("photo.png")
    try image(at: file, type: .png)
    let bytes = try Data(contentsOf: file)
    let output = root.appendingPathComponent("prepared")
    let task = Task {
      unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
      return try PhotoUploadPreparation.prepare(file, mediaType: "image/png", directory: output)
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(!FileManager.default.fileExists(atPath: output.path))
    #expect(try Data(contentsOf: file) == bytes)
  }

  @Test func localSizeAndStorageLimitsPreserveTheOriginal() throws {
    let root = try directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("photo.heic")
    try image(at: file)
    let bytes = try Data(contentsOf: file)
    let blocked = root.appendingPathComponent("not-a-directory")
    try Data([0]).write(to: blocked)
    #expect(throws: PhotoPreparationError.storageFailed) {
      try PhotoUploadPreparation.prepare(file, mediaType: "image/heic", directory: blocked)
    }
    #expect(try Data(contentsOf: file) == bytes)
    let handle = try FileHandle(forWritingTo: file)
    try handle.truncate(atOffset: UInt64(PhotoUploadPreparation.maximumSourceBytes + 1))
    try handle.close()
    #expect(throws: PhotoPreparationError.unreadableImage) {
      try PhotoUploadPreparation.prepare(
        file, mediaType: "image/heic", directory: root.appendingPathComponent("prepared"))
    }
  }
}
