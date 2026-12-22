public import Foundation
import RoostDomain
import RoostIdentity
import RoostNetworking

/// The few values Roost takes out of X's public web scripts, kept across launches: the web
/// client's token and the transaction key-byte indices. The scripts are megabytes and hold up
/// every first read of a launch; their names carry a hash of their content, so a value read
/// once from a name stays right until X publishes another name, which the account's fresh home
/// page then gives. A script without a hash in its name is never remembered.
///
/// The token is the one every visitor's browser gets, not the account's. It stays in Caches,
/// out of backups, and never reaches a log. What is read back is checked as strictly as what a
/// script yields; a damaged file reads as empty.
public actor WebScriptFacts {
  private struct Record: Codable, Equatable {
    var bearer: String?
    var indices: [Int]?
    var used: Date
  }
  static let fileName = "web-script-facts-v1.json"
  private static let maximumRecords = 6
  private static let maximumBytes = 64 * 1024
  private let file: URL?
  private let now: @Sendable () -> Date
  private var records: [String: Record]?

  /// `directory` nil keeps the values for this process only.
  public init(directory: URL?, now: @escaping @Sendable () -> Date = { Date() }) {
    file = directory?.appendingPathComponent(Self.fileName)
    self.now = now
  }

  /// The token the main script or its split startup bundle sends, read once for each script.
  nonisolated func bearer(
    from url: URL, pages: any WebClientPageLoading, profile: BrowserProfile
  ) async throws -> String {
    if let known = await bearer(for: url) { return known }
    let entry = try await pages.script(url, profile: profile)
    let bearer: String
    do {
      bearer = try WebClientDocument.bearer(in: entry)
    } catch .missingBearer {
      guard let startup = try WebClientDocument.startupScript(.main, in: entry, base: url) else {
        throw WebClientMaterialError.missingBearer
      }
      let script = try await pages.script(startup, profile: profile)
      bearer = try WebClientDocument.bearer(in: script)
    }
    await remember(bearer: bearer, for: url)
    return bearer
  }

  func bearer(for script: URL) -> String? {
    guard let value = record(for: script)?.bearer, WebClientDocument.isBearer(value) else {
      return nil
    }
    return value
  }
  func indices(for script: URL) -> XClientTransactionIndices? {
    guard let value = record(for: script)?.indices, !value.isEmpty, value.count <= 16,
      value.allSatisfy({ (0..<100).contains($0) })
    else { return nil }
    return XClientTransactionIndices(all: value)
  }
  func remember(bearer: String, for script: URL) { update(script) { $0.bearer = bearer } }
  func remember(indices: XClientTransactionIndices, for script: URL) {
    update(script) { $0.indices = indices.all }
  }
  /// The values did not work: the next read takes the script again.
  func forget(_ script: URL) {
    var values = loaded()
    guard values.removeValue(forKey: script.absoluteString) != nil else { return }
    save(values)
  }

  /// X refused what was built from these values: every script is read again.
  func reset() {
    guard !loaded().isEmpty else { return }
    save([:])
  }

  /// `main.5e7a1c0dea.js`, `ondemand.s.1a2b3ca.js` or `entry-client-Bx3kP9_q.js`.
  static func namesContent(_ script: URL) -> Bool {
    script.lastPathComponent.wholeMatch(
      of: /(main|ondemand\.s)\.[0-9a-f]{6,}a?\.js|entry-client-[A-Za-z0-9_-]{8,}\.js/) != nil
  }

  private func record(for script: URL) -> Record? {
    Self.namesContent(script) ? loaded()[script.absoluteString] : nil
  }

  private func update(_ script: URL, _ change: (inout Record) -> Void) {
    guard Self.namesContent(script) else { return }
    var values = loaded()
    var record = values[script.absoluteString] ?? Record(used: now())
    let previous = record
    change(&record)
    guard record != previous || values[script.absoluteString] == nil else { return }
    record.used = now()
    values[script.absoluteString] = record
    for (key, _) in values.sorted(by: { $0.value.used > $1.value.used })
      .dropFirst(Self.maximumRecords)
    { values.removeValue(forKey: key) }
    save(values)
  }

  private func loaded() -> [String: Record] {
    if let records { return records }
    var values: [String: Record] = [:]
    if let file, let data = try? Data(contentsOf: file), data.count <= Self.maximumBytes,
      let saved = try? JSONDecoder().decode([String: Record].self, from: data)
    {
      values = saved
    }
    records = values
    return values
  }

  /// Best effort: a value that could not be saved is read from the script at the next launch.
  private func save(_ values: [String: Record]) {
    records = values
    guard var file else { return }
    do {
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      #if os(iOS)
        let options: Data.WritingOptions = [
          .atomic, .completeFileProtectionUntilFirstUserAuthentication,
        ]
      #else
        let options: Data.WritingOptions = .atomic
      #endif
      try JSONEncoder().encode(values).write(to: file, options: options)
      var excluded = URLResourceValues()
      excluded.isExcludedFromBackup = true
      try file.setResourceValues(excluded)
    } catch {}
  }
}
