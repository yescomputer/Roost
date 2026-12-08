#if canImport(UIKit)
  import Foundation
  import RoostMedia
  import UIKit

  /// Decodes an edit source's PNG preview once. Held in `@State`, it keeps the body evaluations
  /// of a crop drag from decoding the same bytes again every frame; it is not observed.
  @MainActor final class DecodedPreviewImage {
    private var source: String?
    private var image: UIImage?
    func image(for source: PhotoEditSource) -> UIImage? {
      let identity = source.sha256 + ":" + String(source.previewPNG.count)
      if identity != self.source {
        self.source = identity
        image = UIImage(data: source.previewPNG)
      }
      return image
    }
  }
#endif
