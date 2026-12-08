import Foundation
public import RoostIdentity

/// Inspect wire metadata before parsing a row, including unknown row types. Module children
/// are inspected separately so an ad child cannot remove its ordinary siblings.
///
/// Every key of the row is inspected, not only the fields where ads are known to appear today,
/// so a marker in a new position still hides the row. Keys and marker values are compared on
/// their UTF-8 bytes, ignoring ASCII case and `_`, without building normalized copies.
public enum PromotedContent {
  private static let moduleChildKeys: Set<String> = [
    "items", "moduleItems", "module_items", "entries", "entry",
  ]
  private static let markerValueKeys: Set<String> = [
    "__typename", "itemType", "entryType", "component", "injectionType", "entryId",
  ]

  public static func containsMarker(_ value: JSONValue, excludingModuleChildren: Bool = false)
    -> Bool
  {
    func visit(_ value: JSONValue, depth: Int) -> Bool {
      guard depth <= 32 else { return true }
      if let object = value.objectValue {
        for (key, item) in object {
          if excludingModuleChildren && moduleChildKeys.contains(key) { continue }
          if item != .null, isMarkerKey(key) { return true }
          if isPromotedFlag(key), item != .null, item != .bool(false) { return true }
          if markerValueKeys.contains(key), let text = item.stringValue,
            containsPromoted(text)
          {
            return true
          }
          // Frame payloads are opaque strings and never inspected or decoded.
          if key != "payload", visit(item, depth: depth + 1) { return true }
        }
      } else if let array = value.arrayValue {
        return array.contains { visit($0, depth: depth + 1) }
      }
      return false
    }
    return visit(value, depth: 0)
  }

  /// `promoted…`, `promotion…`, `adMetadata` or `advertiserResults`, in any case and with any
  /// underscores.
  static func isMarkerKey(_ key: String) -> Bool {
    hasFoldedPrefix(key, "promoted") || hasFoldedPrefix(key, "promotion")
      || equalsFolded(key, "admetadata") || equalsFolded(key, "advertiserresults")
  }

  /// `isPromoted`, in any case and with any underscores.
  static func isPromotedFlag(_ key: String) -> Bool { equalsFolded(key, "ispromoted") }

  private static func hasFoldedPrefix(_ key: String, _ prefix: String) -> Bool {
    var folded = FoldedKey(key)
    return folded.matchPrefix(prefix)
  }

  private static func equalsFolded(_ key: String, _ target: String) -> Bool {
    var folded = FoldedKey(key)
    return folded.matchPrefix(target) && folded.next() == nil
  }

  private static let promotedBytes = Array("promoted".utf8)

  /// Whether `text` contains "promoted" in any ASCII case.
  static func containsPromoted(_ text: String) -> Bool {
    let target = promotedBytes
    let bytes = text.utf8
    guard bytes.count >= target.count else { return false }
    var matched = 0
    var index = bytes.startIndex
    var restart = bytes.startIndex
    while index < bytes.endIndex {
      if lower(bytes[index]) == target[matched] {
        if matched == 0 { restart = index }
        matched += 1
        if matched == target.count { return true }
        index = bytes.index(after: index)
      } else if matched > 0 {
        matched = 0
        index = bytes.index(after: restart)
      } else {
        index = bytes.index(after: index)
      }
    }
    return false
  }

  private static func lower(_ byte: UInt8) -> UInt8 {
    (0x41...0x5A).contains(byte) ? byte + 0x20 : byte
  }

  /// Reads a key's UTF-8 bytes lowercased, skipping `_`.
  private struct FoldedKey {
    private var iterator: String.UTF8View.Iterator

    init(_ key: String) { iterator = key.utf8.makeIterator() }

    mutating func next() -> UInt8? {
      while let byte = iterator.next() {
        if byte != UInt8(ascii: "_") { return PromotedContent.lower(byte) }
      }
      return nil
    }

    mutating func matchPrefix(_ prefix: String) -> Bool {
      for expected in prefix.utf8 where next() != expected { return false }
      return true
    }
  }
}
