#if os(iOS)
  public import Foundation
  public import MetricKit

  @MainActor
  public final class MetricSubscriber: NSObject, MXMetricManagerSubscriber {
    private nonisolated let archive: MetricArchive
    private var started = false

    public override init() {
      let directory = URL.applicationSupportDirectory.appendingPathComponent(
        "Roost/metrics", isDirectory: true)
      archive = MetricArchive(directory: directory)
      super.init()
    }

    public init(archive: MetricArchive) {
      self.archive = archive
      super.init()
    }

    public func start() {
      guard !started else { return }
      started = true
      MXMetricManager.shared.add(self)
      Diagnostics(category: .ui).record(.applicationStarted)
    }

    public func stop() {
      guard started else { return }
      MXMetricManager.shared.remove(self)
      started = false
    }

    public nonisolated func didReceive(_ payloads: [MXMetricPayload]) {
      for payload in payloads {
        archivePayload(payload.jsonRepresentation(), summary: MetricSummary(payload))
      }
    }

    public nonisolated func didReceive(_ payloads: [MXDiagnosticPayload]) {
      for payload in payloads { archivePayload(payload.jsonRepresentation()) }
    }

    private nonisolated func archivePayload(_ data: Data, summary: MetricSummary? = nil) {
      Task {
        do {
          _ = try await archive.store(data, summary: summary)
          Diagnostics(category: .persistence).record(.metricArchived)
        } catch {
          Diagnostics(category: .persistence).record(.metricArchiveFailed)
        }
      }
    }
  }
#endif
