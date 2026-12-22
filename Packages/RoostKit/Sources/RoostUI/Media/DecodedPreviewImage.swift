#if canImport(UIKit)
  import Foundation
  import RoostMedia
  import UIKit

  /// Decodes an edit source's PNG preview once. Held in `@State`, it keeps the body evaluations
  /// of a crop drag from decoding the same bytes again every frame; it is not observed.
  @MainActor final class DecodedPreviewImage {
    private var source: String?
    private var image: UIImage?
    /// `quarterTurns` shows it turned clockwise, as the finished picture will be.
    func image(for source: PhotoEditSource, quarterTurns: Int = 0) -> UIImage? {
      let identity =
        source.sha256 + ":" + String(source.previewPNG.count) + ":" + String(quarterTurns)
      if identity != self.source {
        self.source = identity
        image = UIImage(data: source.previewPNG).flatMap { decoded in
          guard quarterTurns != 0 else { return decoded }
          return decoded.cgImage.flatMap {
            try? PhotoUploadPreparation.turned($0, quarterTurns: quarterTurns)
          }.map(UIImage.init(cgImage:))
        }
      }
      return image
    }
  }
#endif
