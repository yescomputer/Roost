import Foundation
public import RoostDomain
public import RoostIdentity

public enum GifDecodingError: Error, Sendable, Equatable {
  /// No slice, or an error body with no items to show.
  case unusable
}

/// Reads `GifEnumerateCategory` and `GifSearch` (observed 2026-10-20). Only HTTPS addresses on a
/// reviewed GIPHY media host are accepted, so a response cannot point the loader elsewhere.
public enum GifCatalogNormalizer {
  /// Accepts either the whole response body or the already unwrapped `data` object, so the
  /// normalizer reads the same bytes a fixture holds and the pipeline hands over.
  public static func category(_ data: JSONValue, category: GifCategory) throws -> GifPage {
    try page(data, path: ["gif_enumerate_category_slice"])
  }

  public static func search(_ data: JSONValue) throws -> GifPage {
    try page(data, path: ["gif_search_slice"])
  }

  static func page(_ data: JSONValue, path: [String]) throws -> GifPage {
    guard data.objectValue != nil else { throw GifDecodingError.unusable }
    if let errors = data.at(["errors"])?.arrayValue, !errors.isEmpty {
      throw GifDecodingError.unusable
    }
    guard let slice = data.at(path) ?? data.at(["data"] + path), slice.objectValue != nil,
      let rows = slice.at(["items"])?.arrayValue
    else { throw GifDecodingError.unusable }
    var items: [GifCandidate] = []
    var seen: Set<String> = []
    for row in rows {
      guard let item = candidate(row), seen.insert(item.assetID).inserted else { continue }
      items.append(item)
    }
    let cursor = slice.at(["slice_info", "next_cursor"])?.stringValue
    return GifPage(
      items: items,
      nextCursor: cursor.flatMap { value in
        value.isEmpty || value.utf8.count > 128 ? nil : value
      })
  }

  static func candidate(_ row: JSONValue) -> GifCandidate? {
    guard let rawID = row.at(["id"])?.stringValue, rawID.hasPrefix("giphy_"),
      let providerID = row.at(["provider", "id"])?.stringValue,
      let provider = GifProvider(rawValue: providerID),
      let full = GifMediaURL.parse(row.at(["full_image", "url"])?.stringValue),
      GifMediaURL.parse(row.at(["preview_image", "url"])?.stringValue) != nil
    else { return nil }
    let still = GifMediaURL.parse(row.at(["preview_image", "still_image_url"])?.stringValue)
    let thumbnail = row.at(["thumbnail_images"])?.arrayValue?.lazy.compactMap {
      GifMediaURL.parse($0.at(["still_image_url"])?.stringValue)
        ?? GifMediaURL.parse($0.at(["url"])?.stringValue)
    }.first
    let assetID = String(rawID.dropFirst("giphy_".count))
    guard !assetID.isEmpty, assetID.count <= 128 else { return nil }
    func positive(_ value: JSONValue?) -> Int? {
      value?.integerValue.flatMap(Int.init(exactly:)).flatMap { $0 > 0 ? $0 : nil }
    }
    let alt = row.at(["alt_text"])?.stringValue?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return GifCandidate(
      assetID: assetID, provider: provider, altText: alt.flatMap { $0.isEmpty ? nil : $0 },
      previewURL: full, thumbnailURL: thumbnail ?? still,
      width: positive(row.at(["full_image", "width"])),
      height: positive(row.at(["full_image", "height"])))
  }
}
