public import Foundation
public import RoostDomain

public enum VideoContainer: String, Sendable, Codable { case hls, mp4, dash, unknown }
public struct VideoCandidate: Sendable, Equatable {
  public let variant: MediaVariant
  public let width: Int?
  public let height: Int?
  public init(variant: MediaVariant, width: Int? = nil, height: Int? = nil) {
    self.variant = variant
    self.width = width
    self.height = height
  }
  public var container: VideoContainer {
    let mime = variant.contentType?.split(separator: ";", maxSplits: 1).first?
      .trimmingCharacters(in: .whitespaces).lowercased()
    let ext = variant.url.pathExtension.lowercased()
    if ext == "m3u8" || ["application/vnd.apple.mpegurl", "application/x-mpegurl"].contains(mime) {
      return .hls
    }
    if ext == "mpd" || mime == "application/dash+xml" { return .dash }
    if mime == "video/mp4" { return .mp4 }
    if mime == nil || mime == "application/octet-stream", ext == "mp4" { return .mp4 }
    return .unknown
  }
}
public struct QualityEstimate: Sendable, Equatable {
  public enum Evidence: String, Sendable { case dimensions, trustedURL, bitrate, unknown }
  public let shortEdge: Int?
  public let bitrate: Int?
  public let evidence: Evidence
  public init(candidate: VideoCandidate) {
    bitrate = candidate.variant.bitrate.flatMap { $0 > 0 ? $0 : nil }
    if let width = candidate.width, let height = candidate.height, width > 0, height > 0 {
      shortEdge = min(width, height)
      evidence = .dimensions
    } else if let dimensions = Self.dimensions(in: candidate.variant.url) {
      shortEdge = min(dimensions.0, dimensions.1)
      evidence = .trustedURL
    } else {
      shortEdge = nil
      evidence = bitrate == nil ? .unknown : .bitrate
    }
  }
  private static func dimensions(in url: URL) -> (Int, Int)? {
    guard url.scheme?.lowercased() == "https", url.host?.lowercased() == "video.twimg.com",
      url.port == nil || url.port == 443, url.user == nil, url.password == nil
    else { return nil }
    let parts = url.path.split(separator: "/")
    for index in parts.indices where parts[index] == "vid" && parts.indices.contains(index + 1) {
      let position = parts[index + 1] == "avc1" ? index + 2 : index + 1
      guard parts.indices.contains(position) else { continue }
      let size = parts[position].split(separator: "x")
      if size.count == 2, let width = Int(size[0]), let height = Int(size[1]), width > 0, height > 0
      {
        return (width, height)
      }
    }
    return nil
  }
}
/// Playback selection plan for streaming or inline playback. Kept separate from `DownloadPlan`
/// because playable streaming manifests (such as HLS) and directly savable video files follow
/// different selection rules.
public struct PlaybackPlan: Sendable, Equatable {
  public let url: URL
  public let container: VideoContainer
  public let preferredPeakBitRate: Double?
  public let loops: Bool
  public let startsMuted: Bool
  public var preferredShortEdge: Int?

  public init(
    url: URL,
    container: VideoContainer,
    preferredPeakBitRate: Double? = nil,
    loops: Bool = false,
    startsMuted: Bool = false,
    preferredShortEdge: Int? = nil
  ) {
    self.url = url
    self.container = container
    self.preferredPeakBitRate = preferredPeakBitRate
    self.loops = loops
    self.startsMuted = startsMuted
    self.preferredShortEdge = preferredShortEdge
  }
}
/// Save/export selection plan, separate from `PlaybackPlan`. Preserves semantic `MediaKind`
/// (e.g. `.animatedGIF` delivered as an MP4 video variant) so saving handles container vs.
/// semantics accurately and never saves raw HLS playlist text as a video file.
public enum DownloadPlan: Sendable, Equatable {
  case file(url: URL, container: VideoContainer, semanticKind: MediaKind)
  case unavailable(Reason)
  public enum Reason: String, Sendable { case noDirectVideo, unsupportedMedia }
}
public enum VideoPlanner {
  /// Explicit dimensions rank first. In their absence, bitrate orders variants without inventing pixels.
  public static func sorted(_ candidates: [VideoCandidate]) -> [VideoCandidate] {
    candidates.sorted { lhs, rhs in
      let left = QualityEstimate(candidate: lhs)
      let right = QualityEstimate(candidate: rhs)
      if left.shortEdge != right.shortEdge {
        return (left.shortEdge ?? -1) > (right.shortEdge ?? -1)
      }
      if left.bitrate != right.bitrate { return (left.bitrate ?? -1) > (right.bitrate ?? -1) }
      return lhs.variant.url.absoluteString < rhs.variant.url.absoluteString
    }
  }
  public static func playback(
    _ candidates: [VideoCandidate], kind: MediaKind, preferredPeakBitRate: Double? = nil,
    quality: VideoQuality = .auto, environment: MediaEnvironment? = nil,
    startsMuted: Bool? = nil
  ) -> PlaybackPlan? {
    guard kind == .video || kind == .animatedGIF else { return nil }
    let safe = sorted(candidates.filter { (try? MediaURL.validate($0.variant.url)) != nil })
    let edge: Int? =
      switch quality {
      case .auto: nil
      case .high: 1080
      case .standard: 720
      case .low: 360
      }
    let bitrate: Double? =
      switch quality {
      case .auto: preferredPeakBitRate ?? environment.flatMap(InlinePlaybackPolicy.peakBitRate)
      case .high: 6_000_000
      case .standard: 2_000_000
      case .low: 500_000
      }
    let files = safe.filter { $0.container == .mp4 }
    let fitting = files.first { candidate in
      let estimate = QualityEstimate(candidate: candidate)
      if let edge, let actual = estimate.shortEdge { return actual <= edge }
      if let bitrate, let actual = estimate.bitrate { return Double(actual) <= bitrate }
      return edge == nil && bitrate == nil
    }
    guard
      let choice = safe.first(where: { $0.container == .hls })
        ?? fitting ?? (edge == nil && bitrate == nil ? files.first : files.last)
    else { return nil }
    var plan = PlaybackPlan(
      url: choice.variant.url, container: choice.container,
      preferredPeakBitRate: bitrate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil },
      loops: kind == .animatedGIF, startsMuted: startsMuted ?? (kind == .animatedGIF))
    plan.preferredShortEdge = edge
    return plan
  }
  public static func download(_ candidates: [VideoCandidate], kind: MediaKind) -> DownloadPlan {
    guard kind == .video || kind == .animatedGIF else { return .unavailable(.unsupportedMedia) }
    guard
      let choice = sorted(
        candidates.filter {
          [.mp4, .hls].contains($0.container) && (try? MediaURL.validate($0.variant.url)) != nil
        }
      ).first(where: { $0.container == .mp4 })
        ?? sorted(
          candidates.filter {
            $0.container == .hls && (try? MediaURL.validate($0.variant.url)) != nil
          }
        ).first
    else { return .unavailable(.noDirectVideo) }
    return .file(url: choice.variant.url, container: choice.container, semanticKind: kind)
  }
}
