public import CoreGraphics
public import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct DecodedImage: Sendable {
  public let image: CGImage
  public let sourceWidth: Int
  public let sourceHeight: Int
  public let requestedMaximumDimension: Int
  public init(image: CGImage, sourceWidth: Int, sourceHeight: Int, requestedMaximumDimension: Int)
    throws
  {
    guard sourceWidth > 0, sourceHeight > 0, requestedMaximumDimension > 0,
      image.height > 0, image.bytesPerRow <= Int.max / image.height
    else { throw ImageLoadError.invalidRequest }
    self.image = image
    self.sourceWidth = sourceWidth
    self.sourceHeight = sourceHeight
    self.requestedMaximumDimension = requestedMaximumDimension
  }
  public var byteCost: Int { image.bytesPerRow * image.height }
  public var isFullResolution: Bool {
    max(image.width, image.height) >= max(sourceWidth, sourceHeight)
  }
}
public struct ImageLimits: Sendable {
  public static let minimumMemoryBytes = 64 * 1_024 * 1_024
  public static let maximumMemoryBytes = 192 * 1_024 * 1_024

  /// Scales the decoded image memory budget to `physicalMemory / 64`, clamped between 64 MB and
  /// 192 MB (4 GB -> 64 MB, 6 GB -> 96 MB, 8 GB -> 128 MB, 12 GB+ -> 192 MB).
  public static func memoryBytes(forPhysicalMemory physicalMemory: UInt64) -> Int {
    let scaled = physicalMemory / 64
    let clamped = min(UInt64(maximumMemoryBytes), max(UInt64(minimumMemoryBytes), scaled))
    return Int(clamped)
  }

  public let maximumEncodedBytes: Int
  public let maximumSourcePixels: Int
  public let maximumDecodedDimension: Int
  public let memoryBytes: Int
  public let maximumPendingCacheBytes: Int
  public let timeout: TimeInterval
  public let maximumRedirects: Int
  public init(
    maximumEncodedBytes: Int = 32 * 1_024 * 1_024,
    maximumSourcePixels: Int = 128_000_000, maximumDecodedDimension: Int = 4_096,
    memoryBytes: Int = ImageLimits.minimumMemoryBytes, timeout: TimeInterval = 30,
    maximumRedirects: Int = 3, maximumPendingCacheBytes: Int = 64 * 1_024 * 1_024
  ) {
    self.maximumEncodedBytes = maximumEncodedBytes
    self.maximumSourcePixels = maximumSourcePixels
    self.maximumDecodedDimension = maximumDecodedDimension
    self.memoryBytes = memoryBytes
    self.maximumPendingCacheBytes = maximumPendingCacheBytes
    self.timeout = timeout
    self.maximumRedirects = maximumRedirects
  }
  func validate() throws {
    guard maximumEncodedBytes > 0, maximumSourcePixels > 0, maximumDecodedDimension > 0,
      maximumDecodedDimension <= 16_384, memoryBytes >= 0, timeout.isFinite, timeout > 0,
      maximumRedirects >= 0, maximumRedirects <= 10, maximumPendingCacheBytes >= 0
    else { throw ImageLoadError.invalidRequest }
  }
}
public enum ImageLoadError: Error, Sendable {
  case invalidRequest, unavailable, invalidImage, oversizedImage, authenticationRequired, cacheMiss,
    invalidAuthorization, invalidRedirect, tooManyRedirects
  case http(Int)
}
public protocol ImageDecoding: Sendable {
  func decode(_ data: Data, maximumDimension: Int, limits: ImageLimits) async throws -> DecodedImage
}
public struct ImageIODecoder: ImageDecoding {
  public init() {}
  @concurrent
  public func decode(_ data: Data, maximumDimension: Int, limits: ImageLimits) async throws
    -> DecodedImage
  {
    try limits.validate()
    try Task.checkCancellation()
    guard maximumDimension > 0, maximumDimension <= limits.maximumDecodedDimension else {
      throw ImageLoadError.invalidRequest
    }
    guard data.count <= limits.maximumEncodedBytes else { throw ImageLoadError.oversizedImage }
    guard
      let source = CGImageSourceCreateWithData(
        data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
      let type = CGImageSourceGetType(source), let uniformType = UTType(type as String),
      uniformType.conforms(to: .image),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
      let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
      width > 0, height > 0
    else { throw ImageLoadError.invalidImage }
    guard width <= limits.maximumSourcePixels / height else { throw ImageLoadError.oversizedImage }
    let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
    let transposed = (5...8).contains(orientation)
    let displayWidth = transposed ? height : width
    let displayHeight = transposed ? width : height
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: maximumDimension,
      kCGImageSourceShouldCacheImmediately: true,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
      image.height > 0, image.bytesPerRow <= Int.max / image.height
    else { throw ImageLoadError.invalidImage }
    try Task.checkCancellation()
    return try DecodedImage(
      image: image, sourceWidth: displayWidth, sourceHeight: displayHeight,
      requestedMaximumDimension: maximumDimension)
  }
}
