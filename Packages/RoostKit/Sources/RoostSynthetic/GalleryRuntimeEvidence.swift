#if DEBUG
  import Foundation

  /// Explicit local synthetic media evidence. No account, URL or credential is recorded.
  @MainActor enum GalleryRuntimeEvidence {
    static var enabled: Bool { isEnabled() }
    static func isEnabled(arguments: [String] = DevelopmentLaunchArguments.current) -> Bool {
      directoryName(arguments: arguments) != nil
    }
    private static func directoryName(
      arguments: [String] = DevelopmentLaunchArguments.current
    ) -> String? {
      arguments.contains("--roost-synthetic-timelines")
        && arguments.contains("--roost-synthetic-media-collection") ? "roost-media-fixture" : nil
    }
    private static var records: [[String: String]] = []
    static func record(_ fields: [String: String]) {
      guard let directoryName = directoryName() else { return }
      records.append(fields)
      if records.count > 100 { records.removeFirst(records.count - 100) }
      let directory = URL.documentsDirectory.appendingPathComponent(directoryName)
      try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      if let data = try? JSONEncoder().encode(records) {
        try? data.write(
          to: directory.appendingPathComponent("playback-evidence.json"), options: .atomic)
      }
    }
  }
#endif
