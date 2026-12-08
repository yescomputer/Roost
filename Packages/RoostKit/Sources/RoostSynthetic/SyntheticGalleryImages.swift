#if DEBUG
  import RoostPlatform
  import CoreGraphics
  public import Foundation
  import ImageIO
  public import RoostNetworking
  import UniformTypeIdentifiers

  /// Reserved-host bytes for the explicit local collection fixture; no request goes to X.
  public nonisolated struct SyntheticGalleryImages: HTTPTransport {
    public init() {}
    public static func image(_ url: URL) throws -> Data {
      guard
        let context = unsafe CGContext(
          data: nil, width: 64, height: 40, bitsPerComponent: 8,
          bytesPerRow: 64 * 4, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { throw TransportError.invalidResponse }
      let red = url.lastPathComponent.contains("044")
      context.setFillColor(
        CGColor(red: red ? 0.85 : 0.1, green: 0.25, blue: red ? 0.15 : 0.85, alpha: 1))
      context.fill(CGRect(x: 0, y: 0, width: 64, height: 40))
      guard let image = context.makeImage() else { throw TransportError.invalidResponse }
      let data = NSMutableData()
      guard
        let output = CGImageDestinationCreateWithData(
          data, UTType.png.identifier as CFString, 1, nil)
      else { throw TransportError.invalidResponse }
      CGImageDestinationAddImage(output, image, nil)
      guard CGImageDestinationFinalize(output) else { throw TransportError.invalidResponse }
      return data as Data
    }
    public func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
      guard let url = request.url, url.scheme == "https", url.host == "roost-synthetic.invalid",
        url.pathExtension == "png"
      else { throw URLError(.cannotFindHost) }
      if url.lastPathComponent == "missing.png" {
        return NetworkResponse(url: url, status: 404, headers: [:], body: Data())
      }
      let body = try Self.image(url)
      guard body.count <= maximumBytes else { throw TransportError.responseTooLarge }
      return NetworkResponse(
        url: url, status: 200, headers: ["content-type": "image/png"], body: body)
    }
  }
#endif
