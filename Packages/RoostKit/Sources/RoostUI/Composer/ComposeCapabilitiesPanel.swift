import Foundation

/// Human-readable formatting for posting limits in `ComposeCapabilitiesPanel`. Video lengths use
/// reviewed string-catalog keys rather than `Duration.UnitsFormatStyle` so Simplified Chinese keeps
/// spaces between numbers and units and reads naturally ("20 分钟", "2 分 20 秒", "1 小时 5 分").
nonisolated enum ComposeLimitFormat {
  static func duration(
    _ duration: Duration,
    locale: Locale = .current,
    bundle: LocalizedStringResource.BundleDescription = .main
  ) -> LocalizedStringResource {
    let total = max(0, duration.components.seconds)
    let hours = total / 3_600
    let minutes = (total % 3_600) / 60
    let seconds = total % 60
    switch (hours > 0, minutes > 0, seconds > 0) {
    case (true, true, true):
      return LocalizedStringResource(
        "\(hours) hr \(minutes) min \(seconds) sec", locale: locale, bundle: bundle)
    case (true, true, false):
      return LocalizedStringResource(
        "\(hours) hr \(minutes) min", locale: locale, bundle: bundle)
    case (true, false, true):
      return LocalizedStringResource(
        "\(hours) hr \(seconds) sec", locale: locale, bundle: bundle)
    case (true, false, false):
      return LocalizedStringResource("\(hours) hr", locale: locale, bundle: bundle)
    case (false, true, true):
      return LocalizedStringResource(
        "\(minutes) min \(seconds) sec", locale: locale, bundle: bundle)
    case (false, true, false):
      return LocalizedStringResource("\(minutes) min", locale: locale, bundle: bundle)
    case (false, false, _):
      return LocalizedStringResource("\(seconds) sec", locale: locale, bundle: bundle)
    }
  }

  static func byteCount(_ bytes: Int64, locale: Locale = .current) -> String {
    bytes.formatted(.byteCount(style: .file).locale(locale))
  }
}

#if canImport(UIKit)
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import RoostText
  import SwiftUI

  /// What X recognizes for the posting account beside the limits Roost itself applies when
  /// publishing. Recognizing a larger allowance changes nothing Roost sends.
  struct ComposeCapabilitiesPanel: View {
    let model: ComposeCapabilitiesModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
      NavigationStack {
        ReadingForm {
          accountSection
          roostSection
        }
        .navigationTitle("Account limits")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) { ModalCloseButton { dismiss() } }
          ToolbarItem(placement: .primaryAction) {
            Button("Refresh", systemImage: "arrow.clockwise") { model.refresh() }
              .secondaryToolbarTool()
              .disabled(model.state.isReading)
              .accessibilityIdentifier("compose-capabilities-refresh")
          }
        }
      }
      .presentationDetents([.medium, .large])
      .onAppear { model.open() }
      .accessibilityIdentifier("compose-capabilities")
    }

    private var accountSection: some View {
      Section {
        switch model.state {
        case .neverRead where !model.isAvailable:
          StatusRow(
            tone: .failure, Text("This account's limits can't be read in this version of Roost."))
        case .neverRead, .reading:
          StatusRow(working: Text("Reading account limits…"))
            .accessibilityIdentifier("compose-capabilities-reading")
        case .failed(let failure, _):
          StatusRow(
            tone: .failure, Text("Couldn't read account limits"),
            retry: RetryAction(identifier: "compose-capabilities-retry") { model.refresh() })
          Text(Self.reason(failure)).font(.footnote).foregroundStyle(.secondary)
            .accessibilityIdentifier("compose-capabilities-failure")
        case .read: EmptyView()
        }
        if let record = model.state.record {
          ComposeLimitRows(
            characters: record.capabilities.maximumTextLength,
            videoBytes: record.capabilities.maximumVideoBytes,
            videoDuration: record.capabilities.maximumVideoDuration, identifier: "account")
        }
      } header: {
        Text("This account's limits")
      } footer: {
        if let record = model.state.record {
          SettingsFooterLines {
            Text("Read at \(Self.time(record.readAt))")
              .accessibilityIdentifier("compose-capabilities-read-at")
            if let note = Self.extendedNote(record.capabilities) { Text(note) }
          }
        }
      }
    }

    private var roostSection: some View {
      Section {
        ComposeLimitRows(
          characters: PostLength.limit,
          videoBytes: Int64(VideoUploadPreparation.publishingMaximumBytes),
          videoDuration: .seconds(VideoUploadPreparation.publishingMaximumDurationSeconds),
          identifier: "roost")
      } header: {
        Text("Roost's current limits")
      } footer: {
        Text(
          "X counts most Chinese, Japanese and Korean characters and each emoji as two characters, and every link as 23."
        )
      }
    }

    static func time(_ date: Date) -> String {
      Calendar.current.isDateInToday(date)
        ? date.formatted(date: .omitted, time: .shortened)
        : date.formatted(date: .abbreviated, time: .shortened)
    }

    static func extendedNote(_ capabilities: ComposeCapabilities) -> LocalizedStringKey? {
      switch (capabilities.allowsLongPosts, capabilities.usesLongVideoEndpoint) {
      case (true, true):
        "X recognizes long posts and longer videos for this account. Roost doesn't yet support posting beyond its current limits."
      case (true, false):
        "X recognizes long posts for this account. Roost doesn't yet support posting beyond its current limits."
      case (false, true):
        "X recognizes longer videos for this account. Roost doesn't yet support posting beyond its current limits."
      case (false, false): nil
      }
    }

    static func reason(_ failure: ComposeCapabilitiesFailure) -> LocalizedStringKey {
      switch failure {
      case .unavailable: "This account's limits can't be read in this version of Roost."
      case .claimsUnrecognized:
        "X's answer about this account's subscriptions couldn't be recognized."
      case .configurationUnrecognized:
        "This account's feature configuration on X couldn't be recognized."
      case .request(let failure): TimelineFailureLabel.key(failure)
      }
    }
  }

  /// The three limits in one shape for both sections, so X's and Roost's read alike: characters
  /// as a count, sizes in the system's decimal file units and lengths through the string catalog.
  private struct ComposeLimitRows: View {
    let characters: Int
    let videoBytes: Int64
    let videoDuration: Duration
    let identifier: String
    @Environment(\.locale) private var locale

    var body: some View {
      LabeledContent("Character limit") { Text("\(characters) characters") }
        .accessibilityIdentifier("compose-capabilities-\(identifier)-characters")
      LabeledContent("Video size limit") {
        Text(verbatim: ComposeLimitFormat.byteCount(videoBytes, locale: locale))
      }
      .accessibilityIdentifier("compose-capabilities-\(identifier)-video-size")
      LabeledContent("Video length limit") {
        Text(ComposeLimitFormat.duration(videoDuration, locale: locale))
      }
      .accessibilityIdentifier("compose-capabilities-\(identifier)-video-length")
    }
  }
#endif
