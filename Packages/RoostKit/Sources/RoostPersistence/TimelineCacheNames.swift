import Foundation
import RoostDomain
import RoostIdentity
import Synchronization

/// Process-local memo of the timeline cache's partition and page file names (SHA-256 of the
/// sorted JSON identity, unchanged on disk), and of the root's one-time backup exclusion. Shared
/// by one `TimelineFileCache` and its `ConfirmedFactsStore`.
final class TimelineCacheNames: Sendable {
  private struct State {
    var accounts: [AccountID: String] = [:]
    var queries: [QueryIdentity: String] = [:]
    var excludedRoot = false
  }
  private static let maximumQueries = 1_024
  private let state = Mutex(State())

  func account(_ account: AccountID) throws -> String {
    if let name = state.withLock({ $0.accounts[account] }) { return name }
    let name = try Data.sortedJSON(account).sha256Hex
    state.withLock { $0.accounts[account] = name }
    return name
  }

  func query(_ query: QueryIdentity) throws -> String {
    if let name = state.withLock({ $0.queries[query] }) { return name }
    let name = try Data.sortedJSON(query).sha256Hex
    state.withLock { state in
      if state.queries.count >= Self.maximumQueries {
        state.queries.removeAll(keepingCapacity: true)
      }
      state.queries[query] = name
    }
    return name
  }

  /// Creates `url` and excludes `root` from backup once per process, or again whenever the root
  /// itself had to be recreated (the system may purge Caches).
  func createDirectory(_ url: URL, root: URL) throws {
    let manager = FileManager.default
    let rootExisted = manager.fileExists(atPath: root.path)
    try manager.createDirectory(at: url, withIntermediateDirectories: true)
    guard !rootExisted || !state.withLock({ $0.excludedRoot }) else { return }
    var root = root
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try root.setResourceValues(values)
    state.withLock { $0.excludedRoot = true }
  }

  /// Reads at most `maximumBytes + 1` bytes in one call; a longer file reads as oversized.
  static func boundedRead(_ url: URL, maximumBytes: Int) throws -> Data {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    return try file.read(upToCount: maximumBytes + 1) ?? Data()
  }
}
