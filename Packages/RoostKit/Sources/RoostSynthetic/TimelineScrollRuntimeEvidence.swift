#if DEBUG
  import Foundation

  /// Opt-in local geometry evidence for synthetic UI tests. Contains no account, text or URL.
  @MainActor enum TimelineScrollRuntimeEvidence {
    private static var records: [[String: String]] = []
    static func isEnabled(arguments: [String] = DevelopmentLaunchArguments.current) -> Bool {
      let synthetic = arguments.contains("--roost-synthetic-timelines")
      guard arguments.contains("--roost-scroll-restore-evidence"), synthetic,
        let index = arguments.firstIndex(of: "--roost-ui-test"),
        arguments.indices.contains(index + 1), UUID(uuidString: arguments[index + 1]) != nil
      else { return false }
      return true
    }
    static func record(_ fields: [String: String]) {
      guard isEnabled() else { return }
      records.append(fields)
      if records.count > 200 { records.removeFirst(records.count - 200) }
      let directory = URL.documentsDirectory.appendingPathComponent(
        "roost-synthetic-scroll-evidence")
      try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      if let data = try? JSONEncoder().encode(records) {
        try? data.write(to: directory.appendingPathComponent("geometry.json"), options: .atomic)
      }
    }
  }
#endif
