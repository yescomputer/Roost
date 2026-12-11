public import Foundation
public import RoostDomain
import Synchronization

public enum ImageQuality: Int, Sendable, Codable, CaseIterable, Comparable {
  case small, medium, large, original
  public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
  var pbsName: String {
    switch self {
    case .small: "small"
    case .medium: "medium"
    case .large: "large"
    case .original: "orig"
    }
  }
}
/// Keeps explicit user choices separate from `.auto`. Network or power conditions only resolve
/// `.auto` dynamically and never mutate the stored user preference.
public enum ImageQualityPreference: Sendable, Hashable, Codable {
  case auto
  case explicit(ImageQuality)
  public func resolved(environment: MediaEnvironment) -> ImageQuality {
    switch self {
    case .explicit(let quality): quality
    case .auto:
      if environment.isConstrained {
        .small
      } else if environment.isExpensive || environment.isLowPower {
        .medium
      } else {
        .large
      }
    }
  }
}
public struct MediaEnvironment: Sendable, Hashable {
  public let isExpensive: Bool
  public let isConstrained: Bool
  public let isLowPower: Bool
  public let connection: MediaConnection
  public let isConnected: Bool
  public init(
    isExpensive: Bool, isConstrained: Bool, isLowPower: Bool,
    connection: MediaConnection = .unknown, isConnected: Bool = true
  ) {
    self.isExpensive = isExpensive
    self.isConstrained = isConstrained
    self.isLowPower = isLowPower
    self.connection = connection
    self.isConnected = isConnected
  }
}
public enum ImageResourceFamily: String, Sendable, Codable {
  case pbsParameters, pbsSuffix, profileBanner, directMessage, opaque
}
public struct ImageCandidate: Sendable, Equatable, Hashable {
  public let url: URL
  /// Nil is an opaque supplied resource, not a promise of original resolution.
  public let quality: ImageQuality?
  public let maximumDimensionHint: Int?
  public init(url: URL, quality: ImageQuality?, maximumDimensionHint: Int? = nil) {
    self.url = url
    self.quality = quality
    self.maximumDimensionHint = maximumDimensionHint
  }
}
public struct ImageResource: Sendable, Hashable {
  public let identity: String
  public let family: ImageResourceFamily
  public let candidates: [ImageCandidate]
  /// Prefer the requested or next available larger size; otherwise use the best supplied size.
  public func candidate(for quality: ImageQuality) -> ImageCandidate? {
    let known = candidates.compactMap { candidate -> (ImageQuality, ImageCandidate)? in
      guard let quality = candidate.quality else { return nil }
      return (quality, candidate)
    }.sorted { $0.0 < $1.0 }
    return known.first { $0.0 >= quality }?.1 ?? known.last?.1 ?? candidates.first
  }
}
public enum DirectMessageImageSize: Int, Sendable, CaseIterable {
  case size680 = 680
  case size1200 = 1200
  case size2048 = 2048
}
public enum MediaSelectionError: Error, Sendable {
  case insecureURL, emptyVariants, invalidResource
}

enum MediaURL {
  static func validate(_ url: URL) throws {
    guard url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
      url.user == nil, url.password == nil
    else { throw MediaSelectionError.insecureURL }
  }
}

/// Bounded, thread-safe memo for `ImageVariantResolver.resolve` results so repeated SwiftUI body
/// evaluations do not re-parse the same URL on every pass. Failures are never cached.
final class ImageVariantCache: Sendable {
  let limit: Int
  private let storage = Mutex<[URL: ImageResource]>([:])

  init(limit: Int = 4_096) {
    self.limit = max(1, limit)
  }

  func resolve(_ url: URL, using compute: (URL) throws -> ImageResource) throws -> ImageResource {
    if let cached = storage.withLock({ $0[url] }) {
      return cached
    }
    let resolved = try compute(url)
    storage.withLock { map in
      if map[url] == nil {
        if map.count >= limit {
          map.removeAll(keepingCapacity: true)
        }
        map[url] = resolved
      }
    }
    return resolved
  }
}

/// Resolves HTTPS image URLs into family-specific quality candidates while preserving unknown
/// query parameters and signatures. Only recognized CDN resource families are rewritten; opaque
/// URLs remain untouched without fabricating resolution claims.
public enum ImageVariantResolver {
  static let defaultCacheLimit = 4_096
  private static let cache = ImageVariantCache(limit: defaultCacheLimit)

  public static func resolve(_ url: URL) throws -> ImageResource {
    try cache.resolve(url, using: resolveUncached)
  }

  static func resolveUncached(_ url: URL) throws -> ImageResource {
    try MediaURL.validate(url)
    if let banner = profileBanner(url) { return banner }
    guard url.host?.lowercased() == "pbs.twimg.com", url.port == nil || url.port == 443,
      var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      parts.percentEncodedPath.hasPrefix("/media/")
    else { return opaque(url) }
    let file = String(parts.percentEncodedPath.dropFirst("/media/".count))
    let query = parts.queryItems ?? []
    if query.allSatisfy({ ["format", "name"].contains($0.name) }),
      query.filter({ $0.name == "format" }).count == 1,
      query.filter({ $0.name == "name" }).count <= 1,
      let format = query.first(where: { $0.name == "format" })?.value,
      validFormat(format), validID(file),
      query.first(where: { $0.name == "name" }).map({ validName($0.value) }) ?? true
    {
      var canonical = parts
      canonical.scheme = "https"
      canonical.host = "pbs.twimg.com"
      canonical.port = nil
      canonical.fragment = nil
      canonical.queryItems = [URLQueryItem(name: "format", value: format)]
      guard let identity = canonical.url?.absoluteString else { return opaque(url) }
      let candidates = ImageQuality.allCases.compactMap { quality -> ImageCandidate? in
        parts.queryItems = [
          URLQueryItem(name: "format", value: format),
          URLQueryItem(name: "name", value: quality.pbsName),
        ]
        return parts.url.map { ImageCandidate(url: $0, quality: quality) }
      }
      return ImageResource(identity: identity, family: .pbsParameters, candidates: candidates)
    }
    // Unknown query parameters may carry a signature; do not reinterpret or drop any of them.
    guard query.isEmpty else { return opaque(url) }
    let suffix = file.split(separator: ":", omittingEmptySubsequences: false)
    guard (1...2).contains(suffix.count), suffix.count == 1 || validName(String(suffix[1])),
      let dot = suffix[0].lastIndex(of: ".")
    else { return opaque(url) }
    let id = String(suffix[0][..<dot])
    let format = String(suffix[0][suffix[0].index(after: dot)...])
    guard validID(id), validFormat(format) else { return opaque(url) }
    var canonical = parts
    canonical.scheme = "https"
    canonical.host = "pbs.twimg.com"
    canonical.port = nil
    canonical.percentEncodedPath = "/media/" + id
    canonical.queryItems = [URLQueryItem(name: "format", value: format)]
    canonical.fragment = nil
    guard let identity = canonical.url?.absoluteString else { return opaque(url) }
    let candidates = ImageQuality.allCases.compactMap { quality -> ImageCandidate? in
      parts.percentEncodedPath = "/media/" + id + "." + format + ":" + quality.pbsName
      return parts.url.map { ImageCandidate(url: $0, quality: quality) }
    }
    return ImageResource(identity: identity, family: .pbsSuffix, candidates: candidates)
  }

  /// Official web image variants (2026-10-09). A banner's supplied base URL is not an image.
  /// Signed, unfamiliar, or already-sized resources retain their exact supplied URL.
  private static func profileBanner(_ url: URL) -> ImageResource? {
    guard url.host?.lowercased() == "pbs.twimg.com", url.port == nil || url.port == 443,
      var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      parts.query == nil, parts.fragment == nil
    else { return nil }
    let path = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
    guard path.count == 4 || path.count == 5 && path.last == "",
      path[0].isEmpty, path[1] == "profile_banners",
      !path[2].isEmpty, !path[3].isEmpty,
      (path[2] + path[3]).utf8.allSatisfy({ (48...57).contains($0) })
    else { return nil }
    parts.scheme = "https"
    parts.host = "pbs.twimg.com"
    parts.port = nil
    parts.percentEncodedPath = "/profile_banners/" + path[2] + "/" + path[3]
    guard let identity = parts.url?.absoluteString else { return nil }
    let sizes: [(ImageQuality, String, Int)] = [
      (.small, "300x100", 300), (.medium, "600x200", 600),
      (.large, "1080x360", 1080), (.original, "1500x500", 1500),
    ]
    let candidates = sizes.compactMap { quality, size, width -> ImageCandidate? in
      parts.percentEncodedPath = "/profile_banners/" + path[2] + "/" + path[3] + "/" + size
      return parts.url.map {
        ImageCandidate(url: $0, quality: quality, maximumDimensionHint: width)
      }
    }
    return ImageResource(identity: identity, family: .profileBanner, candidates: candidates)
  }

  /// DM syntax is not inferred from a public-image URL. Use only sizes supplied by its adapter.
  public static func directMessage(resourceID: String, variants: [DirectMessageImageSize: URL])
    throws -> ImageResource
  {
    guard !resourceID.isEmpty else { throw MediaSelectionError.invalidResource }
    guard !variants.isEmpty else { throw MediaSelectionError.emptyVariants }
    let candidates = try variants.sorted { $0.key.rawValue < $1.key.rawValue }.map { size, url in
      try MediaURL.validate(url)
      let quality: ImageQuality
      switch size {
      case .size680: quality = .small
      case .size1200: quality = .medium
      case .size2048: quality = .large
      }
      return ImageCandidate(url: url, quality: quality, maximumDimensionHint: size.rawValue)
    }
    return ImageResource(
      identity: "dm:" + resourceID, family: .directMessage, candidates: candidates)
  }
  private static func opaque(_ url: URL) -> ImageResource {
    ImageResource(
      identity: url.absoluteString, family: .opaque,
      candidates: [ImageCandidate(url: url, quality: nil)])
  }
  private static func validID(_ value: String) -> Bool {
    !value.isEmpty
      && value.utf8.allSatisfy {
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
          || $0 == 95
      }
  }
  private static func validFormat(_ value: String) -> Bool {
    ["jpg", "jpeg", "png", "webp"].contains(value)
  }
  private static func validName(_ value: String?) -> Bool {
    value.map { ["thumb", "small", "medium", "large", "orig"].contains($0) } ?? false
  }
}
