#if DEBUG
  import Foundation
  import RoostIdentity
  import RoostUI

  /// Explicit reserved-data capture only; ordinary and live-account runs never write a bitmap.
  @MainActor enum PostImageRuntimeEvidence {
    private static var events: [[String: String]] = []
    static func isEnabled(arguments: [String] = DevelopmentLaunchArguments.current) -> Bool {
      GalleryRuntimeEvidence.isEnabled(arguments: arguments)
        && arguments.contains("--roost-synthetic-post-image")
    }
    static func record(_ record: PostImageProbeRecord) {
      guard isEnabled(), ["800050", "800052"].contains(record.postID) else { return }
      let root = URL.documentsDirectory.appendingPathComponent("roost-post-image-fixture")
      try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      var row = ["event": record.event]
      if let png = record.png, let width = record.width, let height = record.height {
        row["width"] = String(width)
        row["height"] = String(height)
        row["pngBytes"] = String(png.count)
        try? png.write(to: root.appendingPathComponent("preview.png"), options: .atomic)
      }
      events.append(row)
      if events.count > 40 { events.removeFirst(events.count - 40) }
      if let data = try? JSONEncoder().encode(events) {
        try? data.write(to: root.appendingPathComponent("events.json"), options: .atomic)
      }
    }
  }
#endif
