public import Foundation

/// The GIF providers X's own search can return. Only GIPHY was observed, so any other provider
/// is refused rather than passed to the upload step as an unknown origin.
public enum GifProvider: String, Sendable, Equatable, Codable {
  case giphy
  public var displayName: String { "GIPHY" }
}

/// One result of X's GIF search. Every address comes from X's response; the preview is loaded
/// from the GIPHY host it names and the upload step sends only `sourceURL`.
public struct GifCandidate: Sendable, Equatable, Codable, Identifiable {
  public var id: String { assetID }
  /// The provider's own asset ID, without the observed `giphy_` prefix.
  public let assetID: String
  public let provider: GifProvider
  public let altText: String?
  public let previewURL: URL
  public let thumbnailURL: URL?
  public let width: Int?
  public let height: Int?
  public init(
    assetID: String, provider: GifProvider, altText: String?, previewURL: URL,
    thumbnailURL: URL?, width: Int?, height: Int?
  ) {
    self.assetID = assetID
    self.provider = provider
    self.altText = altText
    self.previewURL = previewURL
    self.thumbnailURL = thumbnailURL
    self.width = width
    self.height = height
  }

  /// The exact address the upload step sends as `source_url`: the observed `full_image.url`.
  public var sourceURL: URL { previewURL }
}

/// One page of GIF results. `nextCursor` is opaque; nil ends paging rather than inventing one.
public struct GifPage: Sendable, Equatable, Codable {
  public let provider: GifProvider
  public let items: [GifCandidate]
  public let nextCursor: String?
  public init(provider: GifProvider = .giphy, items: [GifCandidate], nextCursor: String?) {
    self.provider = provider
    self.items = items
    self.nextCursor = nextCursor
  }
}

/// The categories X's picker offers. Only `trending` was observed, so the picker shows exactly
/// the categories this type allows.
public enum GifCategory: String, Sendable, Equatable, Codable, CaseIterable, Identifiable {
  case trending
  public var id: String { rawValue }
}

/// The GIPHY media addresses X's responses used. A GIPHY preview is loaded without any X
/// credential, so only these exact hosts and no others may be loaded or uploaded.
public enum GifMediaURL {
  /// Hosts observed in X's GIF responses (2026-10-20): media0, media2 and media3.giphy.com.
  public static let hosts: Set<String> = [
    "media0.giphy.com", "media1.giphy.com", "media2.giphy.com", "media3.giphy.com",
  ]

  public static func parse(_ text: String?) -> URL? {
    guard let text, text.utf8.count <= 2048, let url = URL(string: text),
      url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
      hosts.contains(host), url.user == nil, url.password == nil,
      url.port == nil || url.port == 443, url.fragment == nil
    else { return nil }
    return url
  }
}
