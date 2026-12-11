import Foundation

/// Local attention only; it never changes X's server unread state.
public struct NotificationViews: Sendable, Equatable {
  public static let maximumCount = 4096
  private static let maximumEntryBytes = 1024
  private static let maximumStoredBytes = 8_388_608

  public let ids: [String]
  public let storedValue: String
  private let idSet: Set<String>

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

  private init(validatedIDs: [String], idSet: Set<String>, storedValue: String) {
    self.ids = validatedIDs
    self.idSet = idSet
    self.storedValue = storedValue
  }

  public init?(_ ids: [String]) {
    guard let seen = Self.validatedSet(for: ids),
      let data = try? JSONEncoder().encode(ids), data.count <= Self.maximumStoredBytes,
      let value = String(data: data, encoding: .utf8)
    else { return nil }
    self.ids = ids
    self.idSet = seen
    self.storedValue = value
  }

  public init?(storedValue: String) {
    guard storedValue.utf8.count <= Self.maximumStoredBytes,
      let ids = try? JSONDecoder().decode([String].self, from: Data(storedValue.utf8)),
      let seen = Self.validatedSet(for: ids)
    else { return nil }
    self.ids = ids
    self.idSet = seen
    self.storedValue = storedValue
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
    var seen = idSet
    var newEntries: [String] = []
    for entry in entries[startIndex...] where seen.insert(entry).inserted {
      newEntries.append(entry)
    }
    let combined: [String]
    let nextSet: Set<String>
    if ids.count + newEntries.count <= Self.maximumCount {
      guard newEntries.allSatisfy(Self.isValidEntry) else { return self }
      combined = ids + newEntries
      nextSet = seen
    } else {
      combined = Array((ids + newEntries).suffix(Self.maximumCount))
      let newTail = combined.suffix(min(combined.count, newEntries.count))
      guard newTail.allSatisfy(Self.isValidEntry) else { return self }
      nextSet = Set(combined)
    }
    guard let data = try? JSONEncoder().encode(combined),
      data.count <= Self.maximumStoredBytes,
      let encoded = String(data: data, encoding: .utf8)
    else { return self }
    return Self(validatedIDs: combined, idSet: nextSet, storedValue: encoded)
  }
}
