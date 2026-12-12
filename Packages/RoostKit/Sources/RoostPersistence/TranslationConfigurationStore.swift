public import Foundation
public import RoostDomain

/// Persists non-secret cloud translation service definitions and global selection atomically
/// under `ApplicationSupportRoot/translation-services-v1.json`.
///
/// API keys are never persisted here; they live exclusively in non-sync local Keychain.
/// Unconfigured and upgraded installations without this file default to built-in X translation.
public actor TranslationConfigurationStore: TranslationConfigurationStoring {
  private struct Envelope: Codable, Sendable {
    let formatVersion: Int
    let configuration: TranslationServiceConfiguration
  }

  private static let formatVersion = 1
  private static let maximumBytes = 512 * 1024
  private let fileURL: URL
  private let writer = AtomicCacheFile()

  public init(root: ApplicationSupportRoot) {
    self.fileURL = root.url.appendingPathComponent(
      "translation-services-v1.json", isDirectory: false)
  }

  public init(fileURL: URL) {
    self.fileURL = fileURL
  }

  public func load() async throws -> TranslationServiceConfiguration {
    let manager = FileManager.default
    guard manager.fileExists(atPath: fileURL.path) else { return .default }
    let values = try fileURL.resourceValues(forKeys: [
      .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
    ])
    guard values.isRegularFile == true, values.isSymbolicLink != true,
      let size = values.fileSize, size > 0, size <= Self.maximumBytes
    else {
      throw PersistenceError.corruptRecord
    }
    let data = try Data(contentsOf: fileURL)
    let envelope = try JSONDecoder().decode(Envelope.self, from: data)
    guard envelope.formatVersion == Self.formatVersion else {
      throw PersistenceError.corruptRecord
    }
    var config = envelope.configuration
    config.services = config.services.map { $0.reconcilingAuthorization() }
    return config
  }

  public func save(_ configuration: TranslationServiceConfiguration) async throws {
    var sanitized = configuration
    sanitized.services = configuration.services.map { $0.reconcilingAuthorization() }
    let envelope = Envelope(formatVersion: Self.formatVersion, configuration: sanitized)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(envelope)
    guard data.count <= Self.maximumBytes else {
      throw PersistenceError.corruptRecord
    }
    try writer.write(
      data, to: fileURL, durable: true, createDirectoryIfMissing: true,
      stagingDirectory: fileURL.deletingLastPathComponent(), checkCancellation: true)
  }
}
