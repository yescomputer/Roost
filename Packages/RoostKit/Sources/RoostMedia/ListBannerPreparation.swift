import CoreGraphics
public import Foundation
import ImageIO
public import RoostDomain
import UniformTypeIdentifiers

/// Local policy: metadata-free, static 3:1 PNG, at most 1200 by 400. The source stays unchanged.
public enum ListBannerPreparation {
  /// One decode, crop and scale in memory to at most 1200 by 400, then one metadata-free PNG.
  public static func prepare(
    _ file: URL, mediaType: String, source: PhotoEditSource,
    crop: MediaPhotoCrop, directory: URL
  ) throws -> URL {
    let image = try ProfilePhotoPreparation.pixels(
      file, mediaType: mediaType, source: source, crop: crop, slot: .banner, maximumSide: 1200)
    guard image.height >= 100, image.width == image.height * 3 else {
      throw ListBannerError.invalidImage
    }
    let data: Data
    do {
      data = try ChoiceImageUploadPreparation.encodePNG(
        image, maximumBytes: ProfilePhotoPreparation.maximumPreparedBytes)
    } catch { throw ListBannerError.invalidImage }
    return try ChoiceImageUploadPreparation.write(data, in: directory)
  }
  public static func validate(_ file: URL) throws {
    try ProfilePhotoPreparation.validate(file, slot: .banner)
    guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
      let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = info[kCGImagePropertyPixelWidth] as? Int,
      let height = info[kCGImagePropertyPixelHeight] as? Int,
      width == height * 3, width <= 1200, height <= 400,
      info[kCGImagePropertyGPSDictionary] == nil,
      info[kCGImagePropertyIPTCDictionary] == nil
    else { throw ListBannerError.invalidImage }
    // ImageIO derives pixel dimensions under Exif even for fresh pixels with nil metadata.
    // These values describe the new bitmap; camera, location and source metadata stay absent.
    if let exif = info[kCGImagePropertyExifDictionary] as? [CFString: Any] {
      guard
        Set(exif.keys).isSubset(of: [
          kCGImagePropertyExifPixelXDimension, kCGImagePropertyExifPixelYDimension,
        ]),
        (exif[kCGImagePropertyExifPixelXDimension] as? Int).map({ $0 == width }) ?? true,
        (exif[kCGImagePropertyExifPixelYDimension] as? Int).map({ $0 == height }) ?? true
      else { throw ListBannerError.invalidImage }
    }
  }
}
