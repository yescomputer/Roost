#if DEBUG && canImport(UIKit)
  import Foundation
  import QuartzCore

  /// Opt-in frame pacing for Simulator performance runs (`--roost-frame-probe`), where
  /// Instruments reports no hitches. A display link on the main run loop sees frames the main
  /// thread delays, not render-server drops. Each wall-clock second appends one line to
  /// `Documents/roost-perf/frames.jsonl`: frames, missed frames, the display's frame interval,
  /// late time, the longest frame and each late frame's time, so hitches can be joined to scroll
  /// intervals. No content.
  final class FramePacingProbe: NSObject {
    private static var shared: FramePacingProbe?
    private var handle: FileHandle?
    private var previous: CFTimeInterval = 0
    private var second = 0
    private var frames = 0
    private var dropped = 0
    private var lateMs = 0.0
    private var longestMs = 0.0
    private var expectedMs = 0.0
    private var late: [String] = []

    static func start() {
      guard shared == nil else { return }
      let probe = FramePacingProbe()
      let directory = URL.documentsDirectory.appendingPathComponent("roost-perf")
      try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let file = directory.appendingPathComponent("frames.jsonl")
      if !FileManager.default.fileExists(atPath: file.path) {
        FileManager.default.createFile(atPath: file.path, contents: nil)
      }
      probe.handle = try? FileHandle(forWritingTo: file)
      _ = try? probe.handle?.seekToEnd()
      CADisplayLink(target: probe, selector: #selector(tick)).add(to: .main, forMode: .common)
      shared = probe
    }

    @objc private func tick(_ link: CADisplayLink) {
      defer { previous = link.timestamp }
      let expected = link.targetTimestamp - link.timestamp
      guard previous > 0, expected > 0 else { return }
      let now = Int(Date().timeIntervalSince1970)
      if now != second {
        flush()
        second = now
      }
      let interval = link.timestamp - previous
      frames += 1
      expectedMs = expected * 1000
      longestMs = max(longestMs, interval * 1000)
      let missed = Int((interval / expected).rounded()) - 1
      if missed > 0 {
        dropped += missed
        lateMs += (interval - expected) * 1000
        // C formatting keeps `%.3f` locale-independent; each specifier matches its argument.
        late.append(
          unsafe String(
            format: "[%.3f,%.3f]", Date().timeIntervalSince1970, (interval - expected) * 1000))
      }
    }

    private func flush() {
      guard frames > 0 else { return }
      let line = unsafe String(
        format: "{\"t\":%d,\"frames\":%d,\"dropped\":%d,\"expectedMs\":%.3f,"
          + "\"lateMs\":%.3f,\"longestMs\":%.3f,\"late\":[%@]}\n",
        second, frames, dropped, expectedMs, lateMs, longestMs, late.joined(separator: ","))
      try? handle?.write(contentsOf: Data(line.utf8))
      frames = 0
      dropped = 0
      lateMs = 0
      longestMs = 0
      late = []
    }
  }
#endif
