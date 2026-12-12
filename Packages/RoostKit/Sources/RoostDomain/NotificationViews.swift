import Foundation

/// Local attention only; it never changes X's server unread state.
public struct NotificationViews: Sendable, Equatable {
  public static let maximumCount = 4096
  private static let maximumEntryBytes = 1024
  private static let maximumStoredBytes = 8_388_608

  public let ids: [String]
  public let storedValue: String
  private let idSet: Set<String>
  private let hasCanonicalStoredValue: Bool

  public static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.ids == rhs.ids
  }

  private static func isValidEntry(_ entry: String) -> Bool {
    !entry.isEmpty && entry.utf8.count <= maximumEntryBytes
  }

  private static func validatedSet(for ids: [String]) -> Set<String>? {
    guard ids.count <= maximumCount else { return nil }
    var seen = Set<String>(minimumCapacity: ids.count)
    for id in ids {
      guard isValidEntry(id), seen.insert(id).inserted else { return nil }
    }
    return seen
  }

  private init(
    validatedIDs: [String], idSet: Set<String>, storedValue: String, hasCanonicalStoredValue: Bool
  ) {
    self.ids = validatedIDs
    self.idSet = idSet
    self.storedValue = storedValue
    self.hasCanonicalStoredValue = hasCanonicalStoredValue
  }

  public init?(_ ids: [String]) {
    if ids.isEmpty {
      self.ids = []
      self.idSet = []
      self.storedValue = "[]"
      self.hasCanonicalStoredValue = true
      return
    }
    guard let seen = Self.validatedSet(for: ids),
      let data = try? JSONEncoder().encode(ids), data.count <= Self.maximumStoredBytes,
      let value = String(data: data, encoding: .utf8)
    else { return nil }
    self.ids = ids
    self.idSet = seen
    self.storedValue = value
    self.hasCanonicalStoredValue = true
  }

  public init?(storedValue: String) {
    if storedValue == "[]" {
      self.ids = []
      self.idSet = []
      self.storedValue = storedValue
      self.hasCanonicalStoredValue = true
      return
    }
    guard storedValue.utf8.count <= Self.maximumStoredBytes,
      let ids = try? JSONDecoder().decode([String].self, from: Data(storedValue.utf8)),
      let seen = Self.validatedSet(for: ids)
    else { return nil }
    self.ids = ids
    self.idSet = seen
    self.storedValue = storedValue
    // Preserve the original bytes (including whitespace and alternate escapes). Only a
    // successful mutation gives us an encoder-produced buffer safe for incremental reuse.
    self.hasCanonicalStoredValue = false
  }

  public func contains(_ id: String) -> Bool {
    idSet.contains(id)
  }

  public func viewing(_ entries: [String]) -> Self {
    guard !entries.isEmpty else { return self }
    var firstNewIndex: Int?
    for index in entries.indices where !idSet.contains(entries[index]) {
      firstNewIndex = index
      break
    }
    guard let startIndex = firstNewIndex else { return self }
    var newEntries: [String] = []
    if entries.index(after: startIndex) == entries.endIndex {
      newEntries.append(entries[startIndex])
    } else {
      var seenNew = Set<String>()
      for entry in entries[startIndex...]
      where !idSet.contains(entry) && seenNew.insert(entry).inserted {
        newEntries.append(entry)
      }
    }
    if newEntries.count >= Self.maximumCount {
      return Self(Array(newEntries.suffix(Self.maximumCount))) ?? self
    }
    guard newEntries.allSatisfy(Self.isValidEntry) else { return self }
    let dropCount = max(0, ids.count + newEntries.count - Self.maximumCount)
    var combined: [String] = []
    combined.reserveCapacity(ids.count - dropCount + newEntries.count)
    combined.append(contentsOf: ids.dropFirst(dropCount))
    combined.append(contentsOf: newEntries)
    guard let encoded = encodeUpdated(combined, dropping: dropCount, adding: newEntries)
    else { return self }
    var nextSet = idSet
    for evicted in ids.prefix(dropCount) { nextSet.remove(evicted) }
    nextSet.formUnion(newEntries)
    return Self(
      validatedIDs: combined, idSet: nextSet, storedValue: encoded, hasCanonicalStoredValue: true)
  }

  private func encodeUpdated(_ combined: [String], dropping count: Int, adding entries: [String])
    -> String?
  {
    let encoder = JSONEncoder()
    guard hasCanonicalStoredValue, count < ids.count else {
      guard let data = try? encoder.encode(combined), data.count <= Self.maximumStoredBytes
      else { return nil }
      return String(data: data, encoding: .utf8)
    }
    // The encoder's closing bracket for the evicted prefix occupies exactly the byte
    // of the following comma in the original array. This also handles escaped delimiters.
    let start: Int
    if count == 0 {
      start = 1
    } else {
      guard let prefix = try? encoder.encode(Array(ids.prefix(count))) else { return nil }
      start = prefix.count
    }
    let bytes = storedValue.utf8
    guard start < bytes.count - 1, let tail = try? encoder.encode(entries),
      bytes.count - start <= Self.maximumStoredBytes - tail.count
    else { return nil }
    let first = bytes.index(bytes.startIndex, offsetBy: start)
    let last = bytes.index(before: bytes.endIndex)
    var result = String()
    result.reserveCapacity(bytes.count - start + tail.count)
    result.append("[")
    result.append(contentsOf: storedValue[first..<last])
    result.append(",")
    result.append(String(decoding: tail.dropFirst(), as: UTF8.self))
    return result
  }
}
