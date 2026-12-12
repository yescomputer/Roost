public import Foundation

/// Cached configuration and normalized X handles from hardlabor.ai's public listed-accounts feed.
public struct HardLaborFilterList: Sendable, Equatable, Codable {
  public static let sourceID = "hard-labor:listed"
  public static let endpoint = URL(string: "https://hardlabor.ai/api/listed")!
  public static let maximumHandles = 100_000
  public static let maximumHandleScalars = 64
  public static let refreshInterval: TimeInterval = 24 * 60 * 60
  public static let disabled = HardLaborFilterList(
    enabled: false, canonicalHandles: [], updatedAt: nil)
  /// An account that has never changed the setting: on, with the list fetched on first load.
  public static let initial = HardLaborFilterList(
    enabled: true, canonicalHandles: [], updatedAt: nil)

  public let enabled: Bool
  /// Canonical lowercased handles without a leading `@`, deduplicated and sorted by UTF-8 bytes.
  public let handles: [String]
  public let updatedAt: Date?

  public init(enabled: Bool, handles: [String], updatedAt: Date?) {
    self.enabled = enabled
    self.handles = Self.isCanonical(handles) ? handles : Self.canonicalize(handles)
    self.updatedAt = updatedAt
  }

  /// Builds a list from a trusted snapshot whose handles were already canonicalized.
  public init(enabled: Bool = true, snapshot: HardLaborListedSnapshot) {
    self.init(enabled: enabled, canonicalHandles: snapshot.handles, updatedAt: snapshot.fetchedAt)
  }

  private init(enabled: Bool, canonicalHandles: [String], updatedAt: Date?) {
    self.enabled = enabled
    self.handles = canonicalHandles
    self.updatedAt = updatedAt
  }

  /// Returns a copy with `enabled` toggled, reusing the already-canonical handle list.
  public func withEnabled(_ enabled: Bool) -> HardLaborFilterList {
    HardLaborFilterList(enabled: enabled, canonicalHandles: handles, updatedAt: updatedAt)
  }

  public static func normalizeHandle(_ raw: String) -> String? {
    if raw.utf8.allSatisfy({ $0 < 0x80 }) { return normalizeASCIIHandle(raw) }
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("@") {
      trimmed.removeFirst()
    }
    guard !trimmed.isEmpty, trimmed.unicodeScalars.count <= maximumHandleScalars else { return nil }
    let normalized = trimmed.precomposedStringWithCanonicalMapping.lowercased()
    guard
      normalized.unicodeScalars.allSatisfy({ scalar in
        !CharacterSet.whitespacesAndNewlines.contains(scalar)
          && !CharacterSet.controlCharacters.contains(scalar)
          && scalar != "@"
      })
    else { return nil }
    return normalized
  }

  /// The ASCII-only form of `normalizeHandle`: NFC changes nothing, and whitespace, control
  /// characters and case are decided per byte.
  private static func normalizeASCIIHandle(_ raw: String) -> String? {
    func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || (0x09...0x0D).contains(byte) }
    let bytes = raw.utf8
    var start = bytes.startIndex
    var end = bytes.endIndex
    while start < end, isSpace(bytes[start]) { start = bytes.index(after: start) }
    while start < end, isSpace(bytes[bytes.index(before: end)]) { end = bytes.index(before: end) }
    if start < end, bytes[start] == UInt8(ascii: "@") { start = bytes.index(after: start) }
    let body = bytes[start..<end]
    guard !body.isEmpty, body.count <= maximumHandleScalars else { return nil }
    var result: [UInt8] = []
    result.reserveCapacity(body.count)
    for byte in body {
      guard byte > 0x20, byte != 0x7F, byte != UInt8(ascii: "@") else { return nil }
      result.append((0x41...0x5A).contains(byte) ? byte + 0x20 : byte)
    }
    return String(decoding: result, as: UTF8.self)
  }

  /// Whether `handles` is already what `canonicalize` would return: each handle normalized and
  /// the list strictly ascending by UTF-8 bytes (so without duplicates). Linear, with no sort.
  static func isCanonical(_ handles: [String]) -> Bool {
    guard handles.count <= maximumHandles else { return false }
    var previous: String?
    for handle in handles {
      guard normalizeHandle(handle) == handle else { return false }
      if let previous, !previous.utf8.lexicographicallyPrecedes(handle.utf8) { return false }
      previous = handle
    }
    return true
  }

  public static func canonicalize(_ raw: [String]) -> [String] {
    var seen: Set<String> = []
    seen.reserveCapacity(min(raw.count, maximumHandles))
    var result: [String] = []
    result.reserveCapacity(min(raw.count, maximumHandles))
    for item in raw {
      guard let handle = normalizeHandle(item), seen.insert(handle).inserted else { continue }
      result.append(handle)
      if result.count == maximumHandles { break }
    }
    result.sort { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    return result
  }

  public func needsRefresh(now: Date) -> Bool {
    guard enabled else { return false }
    guard let updatedAt, !handles.isEmpty else { return true }
    return now.timeIntervalSince(updatedAt) >= Self.refreshInterval
  }

  /// Build once when loaded or updated; timeline projections reuse this O(1) lookup matcher.
  public func makeMatcher() -> HardLaborHandleMatcher {
    guard enabled, !handles.isEmpty else { return .empty }
    return HardLaborHandleMatcher(normalizedHandles: Set(handles))
  }

  private enum CodingKeys: String, CodingKey { case enabled, handles, updatedAt }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let enabled = try container.decode(Bool.self, forKey: .enabled)
    let handles = try container.decode([String].self, forKey: .handles)
    let updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt)
    guard handles.count <= Self.maximumHandles else {
      throw DecodingError.dataCorruptedError(
        forKey: .handles, in: container, debugDescription: "Too many handles")
    }
    guard Self.isCanonical(handles) else {
      throw DecodingError.dataCorruptedError(
        forKey: .handles, in: container, debugDescription: "Noncanonical hard-labor handle list")
    }
    self.enabled = enabled
    self.handles = handles
    self.updatedAt = updatedAt
  }
}

/// Constant-time matcher for hardlabor.ai listed X handles.
public struct HardLaborHandleMatcher: Sendable, Equatable {
  private let handles: Set<String>
  public static let empty = HardLaborHandleMatcher(normalizedHandles: [])

  public init(handles: [String]) {
    self.handles = Set(HardLaborFilterList.canonicalize(handles))
  }

  init(normalizedHandles: Set<String>) {
    self.handles = normalizedHandles
  }

  public var isEmpty: Bool { handles.isEmpty }
  public var count: Int { handles.count }

  public func matchedHandle(_ raw: String?) -> String? {
    guard !handles.isEmpty, let raw, let normalized = HardLaborFilterList.normalizeHandle(raw)
    else { return nil }
    return handles.contains(normalized) ? normalized : nil
  }

  public func matches(_ raw: String?) -> Bool {
    matchedHandle(raw) != nil
  }
}

/// Verified payload returned by hardlabor.ai's public listed-accounts endpoint.
public struct HardLaborListedSnapshot: Sendable, Equatable {
  public let handles: [String]
  public let fetchedAt: Date

  public init(handles: [String], fetchedAt: Date) {
    self.handles = HardLaborFilterList.canonicalize(handles)
    self.fetchedAt = fetchedAt
  }
}
