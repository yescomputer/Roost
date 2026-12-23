import Darwin
import Foundation
import RoostDomain
import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

/// What to gather before the bug form on GitHub opens, and what Roost fills in there.
struct ReportIssueView: View {
  let updates: AppUpdateModel
  @Environment(\.readingDiagnostics.metricArchive) private var archive
  private let system = ReportedSystem.current

  var body: some View {
    ReadingForm {
      Section {
        LabeledContent("Roost version", value: updates.reportedVersion)
        LabeledContent("System and device", value: system)
      } footer: {
        Text("Roost fills these in on GitHub’s form. You can change them before you submit.")
      }
      if let archive {
        Section {
          NavigationLink {
            DiagnosticReportsView(archive: archive)
          } label: {
            Text("Export diagnostics").foregroundStyle(.primary)
          }
          .accessibilityIdentifier("report-issue-diagnostics")
        } footer: {
          Text("Export diagnostics first, save the file, then attach it to the form.")
        }
      }
      Section("If Roost quit unexpectedly") {
        Text(
          "Attach the crash log too. In the system’s Settings, open Privacy & Security › Analytics & Improvements › Analytics Data, choose the latest entry that starts with “Roost”, and save it to Files."
        )
        Text(
          "GitHub doesn’t accept .ips files. In Files, touch and hold the log, choose Compress, and attach the .zip file."
        )
      }
      .font(.subheadline)
      Section {
        ExternalLinkRow(
          title: "Continue on GitHub",
          url: AppUpdateMetadata.bugReportURL(version: updates.reportedVersion, system: system)
        )
        .accessibilityIdentifier("report-issue-continue")
      } footer: {
        Text(
          "Issues are public. Crash logs aren’t redacted by Roost, so check them before you attach them."
        )
      }
    }
    .navigationTitle("Report an issue")
    #if os(iOS)
      .navigationBarTitleDisplayMode(.inline)
    #endif
    .accessibilityIdentifier("report-issue")
  }
}

/// "iOS 26.2, iPhone17,1": the system and Apple's model identifier, never the device's name.
enum ReportedSystem {
  static let current: String = {
    #if canImport(UIKit)
      let device = UIDevice.current
      return "\(device.systemName) \(device.systemVersion), \(model)"
    #else
      return "macOS \(ProcessInfo.processInfo.operatingSystemVersionString), \(model)"
    #endif
  }()

  private static var model: String {
    #if targetEnvironment(simulator)
      return (ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? "")
        + " Simulator"
    #else
      var size = 0
      guard unsafe sysctlbyname("hw.machine", nil, &size, nil, 0) == 0, size > 0 else {
        return "unknown"
      }
      var bytes = [UInt8](repeating: 0, count: size)
      guard unsafe sysctlbyname("hw.machine", &bytes, &size, nil, 0) == 0 else {
        return "unknown"
      }
      return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    #endif
  }
}
