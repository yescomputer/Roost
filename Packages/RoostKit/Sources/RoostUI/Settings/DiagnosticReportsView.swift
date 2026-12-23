import Foundation
import RoostDiagnostics
import SwiftUI

struct DiagnosticReportsView: View {
  let archive: MetricArchive
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.readingDiagnostics.diagnosticExporter) private var exporter
  @State private var reports: [MetricReport] = []
  @State private var recentEvents: [ControlledLogEvent] = []
  @State private var loading = true
  @State private var loadFailed = false
  @State private var exportFailed = false
  @State private var exportRequest: UUID?
  @State private var reviewing: DiagnosticExportFile?
  @State private var prepared: DiagnosticExportFile?
  @State private var authenticationFailed = false
  @State private var omittedReports = 0
  @State private var logsUnavailable = false

  var body: some View {
    ReadingList {
      // With no reports the card says so, as every grouped page's empty section does.
      Section {
        if empty {
          InlineState(empty: Text("No diagnostic reports yet"))
            .accessibilityIdentifier("diagnostics-empty")
        }
        ForEach(reports) { report in
          NavigationLink {
            DiagnosticReportDetail(report: report)
          } label: {
            VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
              if let date = report.archivedAt {
                ReadingDate(date: date, exact: true, includesTime: true)
              }
              Text(title(report.status)).font(.footnote).foregroundStyle(.secondary)
            }
          }
          .accessibilityIdentifier("diagnostic-report")
        }
      } header: {
        Text("Saved reports")
      } footer: {
        SettingsFooterLines {
          if empty {
            if exporter == nil {
              Text("Reports arrive periodically. A new installation may have none.")
            } else {
              Text(
                "You can still export device and version information and available app events.")
            }
          }
          Text("Reports stay on this device until you export them.")
        }
      }
      if !recentEvents.isEmpty {
        Section("Recent app events") {
          ForEach(recentEvents.suffix(25).reversed().enumerated(), id: \.offset) {
            _, entry in
            VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
              Text(verbatim: title(entry))
                .font(.subheadline.monospaced())
              Text(DiagnosticEventCopy.explanation(entry.event)).font(.footnote)
              ReadingDate(
                date: Date(timeIntervalSince1970: entry.timestamp), exact: true,
                includesTime: true
              )
              .font(.footnote).foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("diagnostic-recent-event")
          }
        }
      }
      if exporter != nil {
        Section {
          if exportRequest != nil { StatusRow(working: Text("Preparing diagnostics…")) }
          if logsUnavailable {
            StatusRow(
              tone: .failure,
              Text("App events could not be read. The export includes the other diagnostics."))
          }
          if omittedReports > 0 {
            LabeledContent("Reports omitted from export", value: omittedReports, format: .number)
          }
          if authenticationFailed {
            StatusRow(
              tone: .failure, Text("Device authentication is required to export diagnostics."))
          }
          if exportFailed {
            StatusRow(tone: .failure, Text("Diagnostics could not be exported. Please try again."))
          }
        } footer: {
          SettingsFooterLines {
            Text(
              "Exports include redacted metrics, controlled app events, and device and version information. Unreadable or oversized reports are omitted."
            )
            Text("You can read everything in the export before you share it.")
          }
        }
      }
      // The page's own state, last.
      if loading || loadFailed {
        Section {
          if loading { StatusRow(working: Text("Loading…")) }
          if loadFailed {
            StatusRow(
              tone: .failure, Text("Diagnostic reports could not be read."),
              retry: RetryAction { Task { await load() } })
          }
        }
      }
    }
    .navigationTitle("Diagnostics")
    .toolbar {
      ToolbarItem(placement: .primaryAction) {
        if exporter != nil {
          Button("Export diagnostics", systemImage: "square.and.arrow.up") {
            exportRequest = UUID()
          }
          .disabled(exportRequest != nil || prepared != nil)
          .secondaryToolbarTool()
          .accessibilityIdentifier("export-diagnostics")
        }
      }
    }
    .accessibilityIdentifier("diagnostics-page")
    .task { await load() }
    .refreshable { await load() }
    .task(id: exportRequest) {
      guard let request = exportRequest, let exporter else { return }
      defer { if exportRequest == request { exportRequest = nil } }
      authenticationFailed = false
      exportFailed = false
      do {
        let file = try await exporter.prepare()
        guard !Task.isCancelled, exportRequest == request else {
          await exporter.discard(file)
          return
        }
        prepared = file
        omittedReports = file.omittedReports
        logsUnavailable = !file.logsAvailable
        exportFailed = false
        authenticationFailed = false
        reviewing = file
      } catch DiagnosticExportFailure.cancelled {
        // Cancelling authentication does not create or share a bundle.
      } catch DiagnosticExportFailure.authenticationUnavailable {
        if !Task.isCancelled { authenticationFailed = true }
      } catch { if !Task.isCancelled { exportFailed = true } }
    }
    .sheet(item: $reviewing, onDismiss: discardExport) { file in
      DiagnosticExportReview(file: file) { reviewing = nil }
    }
    .onDisappear { exportRequest = nil }
    .onChange(of: scenePhase) { if scenePhase == .background { exportRequest = nil } }
  }

  private func discardExport() {
    guard let prepared, let exporter else { return }
    self.prepared = nil
    Task { await exporter.discard(prepared) }
  }

  private func load() async {
    loading = true
    defer { loading = false }
    recentEvents = DiagnosticEventBuffer.shared.snapshot().events
    do {
      let result = try await archive.reports()
      try Task.checkCancellation()
      reports = result
      loadFailed = false
    } catch { if !Task.isCancelled { loadFailed = true } }
  }

  private var empty: Bool { !loading && !loadFailed && reports.isEmpty }

  /// Event names stay untranslated so a reader can quote them; the stage says where it stopped.
  private func title(_ entry: ControlledLogEvent) -> String {
    ([entry.category.rawValue, entry.event.rawValue] + [entry.stage?.rawValue].compactMap { $0 })
      .joined(separator: " · ")
  }

  private func title(_ status: MetricReportStatus) -> LocalizedStringKey {
    switch status {
    case .summarized: "Performance summary"
    case .legacy: "Redacted report without a numeric summary"
    case .unsupportedSummary: "Numeric summary could not be read"
    case .unreadable: "Report unavailable"
    }
  }
}

/// What a controlled event means, under its untranslated name: routine records say they are
/// routine, so a reader does not take a sample for a fault.
nonisolated enum DiagnosticEventCopy {
  static func explanation(_ event: DiagnosticEvent) -> LocalizedStringResource {
    switch event {
    case .applicationStarted: "Roost started."
    case .metricArchived: "Routine: a performance report was saved."
    case .cacheCleaned: "Routine: old cached data was cleaned up."
    case .videoPlaybackAccessSampled: "Routine: a sample of video playback was recorded."
    case .sessionRecoveryStarted: "Roost began checking the saved sign-in."
    case .sessionRecoverySucceeded: "The saved sign-in works again."
    case .sessionRecoveryFailed, .sessionRestoreFailed:
      "The saved sign-in could not be used."
    case .requestFailed: "A request did not finish."
    case .requestChallenged: "X asked for a verification."
    case .cookieRotationConflict, .cookieCommitFailed:
      "An update to the sign-in could not be saved."
    case .cacheCleanupFailed, .mediaCacheAccessFlushFailed, .historyRetentionFailed,
      .customTimelineRetentionFailed, .pageRetentionFailed, .mediaRetentionFailed,
      .seenRetentionFailed, .draftRetentionFailed, .attachmentRetentionFailed,
      .publicationCleanupFailed, .uploadReceiptCleanupFailed:
      "Some old data on this device could not be cleaned up."
    case .cacheReadFailed, .cacheWriteFailed, .cacheOverlayCommitFailed, .mediaCacheStoreFailed,
      .mediaCacheReadFailed, .mediaLayoutLockFailed:
      "Cached content could not be read or saved. It can be read from X again."
    case .pollVoteJournalSynchronizationFailed, .listCreationJournalSynchronizationFailed,
      .listDeletionJournalSynchronizationFailed, .listBannerJournalSynchronizationFailed,
      .mutedKeywordJournalSynchronizationFailed, .profileEditJournalSynchronizationFailed,
      .chatOutboxJournalSynchronizationFailed, .persistenceCommitFailed,
      .persistenceTransactionFailed:
      "A change could not be saved on this device."
    case .pinnedTimelineLeft: "Home left a pinned timeline that is no longer pinned."
    case .openedPostLeft: "A post opened from a notice was closed right away."
    case .publicationFailed, .threadPublicationFailed: "A post could not be published."
    case .publicationReceiptReadFailed, .publicationRestoreFailed, .threadRecoveryReadFailed:
      "The state of an earlier post could not be read."
    case .chatKeyringFailed, .chatSignatureInvalid, .chatPINClearFailed:
      "Private messages could not be unlocked or verified."
    case .metricArchiveFailed, .diagnosticCopyFailed, .runtimeEvidenceFailed:
      "A diagnostic record could not be saved."
    }
  }
}

private struct DiagnosticReportDetail: View {
  let report: MetricReport
  var body: some View {
    Group {
      if let summary = report.summary {
        DiagnosticSummaryList(summary: summary)
      } else if report.status == .unreadable {
        PageState(failure: Text("Report unavailable"), systemImage: "doc.badge.ellipsis")
      } else {
        PageState(
          empty: Text("No numeric summary"), systemImage: "chart.xyaxis.line",
          description: Text(
            "A readable redacted report can still be included in the diagnostic export."))
      }
    }
    .navigationTitle("Report")
    .accessibilityIdentifier("diagnostic-detail")
  }
}

private struct DiagnosticSummaryList: View {
  let summary: MetricSummary
  var body: some View {
    ReadingList {
      Section {
        LabeledContent("Period start") {
          ReadingDate(
            date: Date(timeIntervalSince1970: summary.periodStart), exact: true,
            includesTime: true)
        }
        LabeledContent("Period end") {
          ReadingDate(
            date: Date(timeIntervalSince1970: summary.periodEnd), exact: true, includesTime: true)
        }
        if summary.includesMultipleAppVersions {
          Text("This report includes more than one app version.")
        }
      } header: {
        Text("Reporting period")
      }
      Section {
        if let value = summary.cpuSeconds {
          LabeledContent(
            "CPU time (s)", value: value, format: .number.precision(.fractionLength(2)))
        }
        if let value = summary.peakMemoryBytes {
          LabeledContent(
            "Peak memory (MiB)", value: value / 1_048_576,
            format: .number.precision(.fractionLength(1)))
        }
        if let value = summary.scrollHitchRatio {
          LabeledContent(
            "Scroll hitch ratio", value: value, format: .percent.precision(.fractionLength(2)))
        }
        if let histogram = summary.firstDraw {
          LabeledContent("Launch samples", value: histogram.sampleCount, format: .number)
          if let bound = histogram.upperBoundSeconds(percentile: 95) {
            LabeledContent(
              "First draw P95 upper bound (s)", value: bound,
              format: .number.precision(.fractionLength(3))
            )
            .accessibilityIdentifier("metric-first-draw")
          }
        }
        if let histogram = summary.resume {
          LabeledContent("Resume samples", value: histogram.sampleCount, format: .number)
          if let bound = histogram.upperBoundSeconds(percentile: 95) {
            LabeledContent(
              "Resume P95 upper bound (s)", value: bound,
              format: .number.precision(.fractionLength(3)))
          }
        }
      } header: {
        Text("Measurements")
      } footer: {
        SettingsFooterLines {
          Text(
            "Percentiles show histogram bucket upper bounds. First draw does not measure when cached posts become readable."
          )
          Text(
            "Missing measurements are not zero. These reports do not automatically establish that performance targets were met."
          )
        }
      }
    }
  }
}

/// Everything the exported archive holds, readable before it goes anywhere.
private struct DiagnosticExportReview: View {
  let file: DiagnosticExportFile
  let close: () -> Void
  var body: some View {
    NavigationStack {
      ReadingList {
        Section {
          ForEach(file.entries) { entry in
            NavigationLink {
              DiagnosticEntryText(entry: entry)
            } label: {
              VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
                Text(summary(entry.name))
                Text(
                  verbatim: entry.name.rawValue + " · "
                    + Int64(entry.byteCount).formatted(.byteCount(style: .file))
                )
                .font(.footnote).foregroundStyle(.secondary)
              }
            }
            .accessibilityIdentifier("diagnostic-export-" + entry.name.rawValue)
          }
        } footer: {
          Text("This is everything in the export. Nothing leaves this device until you share it.")
        }
      }
      .navigationTitle("Review diagnostics")
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { ModalCloseButton(action: close) }
        ToolbarItem(placement: .primaryAction) {
          ShareLink("Share diagnostics", item: file.url)
            .secondaryToolbarTool()
            .accessibilityIdentifier("share-diagnostics")
        }
      }
    }
    .accessibilityIdentifier("diagnostic-export-review")
  }
  private func summary(_ name: DiagnosticExportEntry.Name) -> LocalizedStringKey {
    switch name {
    case .system: "Device and version"
    case .events: "Recent app events"
    case .metrics: "Redacted system reports"
    }
  }
}

private struct DiagnosticEntryText: View {
  let entry: DiagnosticExportEntry
  var body: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 0) {
        ForEach(entry.lines.enumerated(), id: \.offset) { _, line in
          Text(verbatim: line).font(.caption.monospaced())
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        if entry.truncated {
          Text("Only the beginning is shown here. The export includes the whole file.")
            .font(.footnote).foregroundStyle(.secondary)
            .padding(.top, ReadingStyle.columnSpacing)
        }
      }
      .padding(ReadingStyle.pageInset)
    }
    .modifier(ReadingPageBackground())
    .navigationTitle(Text(verbatim: entry.name.rawValue))
    #if os(iOS)
      .navigationBarTitleDisplayMode(.inline)
    #endif
    .accessibilityIdentifier("diagnostic-export-text")
  }
}
