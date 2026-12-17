#if canImport(UIKit)
  import Foundation
  import RoostAppleBridges
  import RoostDomain
  import RoostIdentity
  import RoostPlatform
  import SwiftUI

  private struct SnifferWebRepresentable: UIViewControllerRepresentable {
    let controller: WebTimelineSnifferController
    func makeUIViewController(context: Context) -> WebTimelineSnifferController { controller }
    func updateUIViewController(_ uiViewController: WebTimelineSnifferController, context: Context)
    {}
    static func dismantleUIViewController(
      _ uiViewController: WebTimelineSnifferController, coordinator: ()
    ) {
      uiViewController.stop()
    }
  }

  struct TimelineSnifferSheet: View {
    @Environment(\.readingDisplay.accent) private var readingAccent
    let owner: AccountRef
    let service: AccountService
    let model: CustomTimelinesModel
    var onSaved: ((CustomTimelineSource) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var preset: WebTimelineSnifferPreset = .explore
    @State private var controller: WebTimelineSnifferController?
    @State private var syntheticCandidates: [SniffedTimelineCandidate] = []
    @State private var prepared = false
    @State private var selectedCandidate: SniffedTimelineCandidate?

    private var displayedCandidates: [SniffedTimelineCandidate] {
      let raw =
        model.syntheticCandidates != nil
        ? syntheticCandidates : (controller?.state.candidates ?? [])
      let timelines = raw.filter(\.looksLikeTimeline)
      let others = raw.filter { !$0.looksLikeTimeline }
      return timelines + others
    }

    var body: some View {
      NavigationStack {
        VStack(spacing: 0) {
          presetStrip
          Divider()
          browserRegion
            .frame(maxWidth: .infinity)
            .frame(height: 250)
          Divider()
          candidateList
        }
        .navigationTitle("Custom source explorer")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") { dismiss() }
              .accessibilityIdentifier("sniffer-cancel")
          }
          ToolbarItem(placement: .primaryAction) {
            Button("Reload", systemImage: "arrow.clockwise") { reloadCurrentPreset() }
              .labelStyle(.iconOnly)
              .accessibilityIdentifier("sniffer-reload")
          }
        }
        .navigationDestination(item: $selectedCandidate) { candidate in
          SniffedCandidateInspectorView(
            candidate: candidate, owner: owner, model: model
          ) { saved in
            onSaved?(saved)
            dismiss()
          }
        }
      }
      .task(id: owner) {
        await setupSession()
      }
      .onChange(of: model.owner) {
        if model.owner != owner { dismiss() }
      }
      .onDisappear {
        controller?.stop()
      }
      .accessibilityIdentifier("timeline-sniffer-sheet")
    }

    private var presetStrip: some View {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: ReadingStyle.columnSpacing) {
          ForEach(WebTimelineSnifferPreset.allCases) { item in
            let selected = preset == item
            Button {
              choosePreset(item)
            } label: {
              Text(presetLabel(item))
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                  Capsule().fill(
                    selected ? readingAccent.opacity(0.16) : Color.secondary.opacity(0.1))
                )
                .foregroundStyle(selected ? readingAccent : Color.primary)
            }
            .buttonStyle(.plain)
            .frame(minHeight: ReadingStyle.minimumTap)
            .accessibilityIdentifier("sniffer-preset-" + item.rawValue)
          }
        }
        .padding(.horizontal, ReadingStyle.pageInset)
        .padding(.vertical, 4)
      }
    }

    @ViewBuilder private var browserRegion: some View {
      if model.syntheticCandidates != nil {
        VStack(spacing: 10) {
          HStack(spacing: ReadingStyle.componentSpacing) {
            Image(systemName: "lock.fill").foregroundStyle(.secondary)
            Text(verbatim: preset.url.absoluteString)
              .font(.caption.monospaced())
              .foregroundStyle(.secondary)
              .lineLimit(1)
            Spacer()
          }
          .padding(.horizontal, ReadingStyle.pageInset)
          .padding(.top, 10)
          Spacer()
          Image(systemName: "antenna.radiowaves.left.and.right")
            .font(.largeTitle)
            .foregroundStyle(.tint)
          Text("Browse X above to discover read-only timeline feeds")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, ReadingStyle.pageInset)
          Spacer()
        }
        .background(Color(uiColor: .secondarySystemBackground))
      } else if let controller {
        let state = controller.state
        if state.failure == .tls {
          WebTLSFailureView(host: state.currentHost)
        } else {
          VStack(spacing: 0) {
            HStack(spacing: ReadingStyle.componentSpacing) {
              Image(systemName: "lock.fill").foregroundStyle(.secondary)
              Text(verbatim: state.currentHost).lineLimit(1)
              Spacer()
              if state.loading { ProgressView().controlSize(.small) }
            }
            .font(.caption)
            .padding(.horizontal, ReadingStyle.pageInset)
            .padding(.vertical, 6)
            .background(.bar)
            if state.failure != nil {
              HStack(spacing: 12) {
                Text("Page could not be loaded.")
                  .font(.footnote)
                Spacer()
                Button("Retry") { controller.reload() }
                  .font(.footnote.weight(.semibold))
              }
              .padding(.horizontal, ReadingStyle.pageInset)
              .padding(.vertical, 6)
              .background(.regularMaterial)
            }
            SnifferWebRepresentable(controller: controller)
          }
        }
      } else if prepared {
        ContentUnavailableView(
          "Browser session unavailable",
          systemImage: "globe.badge.chevron.backward",
          description: Text(
            "This account’s isolated browser session is not available on this device.")
        )
      } else {
        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }

    private var candidateList: some View {
      List {
        Section {
          if displayedCandidates.isEmpty {
            VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
              Text("No read queries captured yet.")
                .font(.subheadline.weight(.medium))
              Text(
                "Open a list, topic, community, or search above — read-only GraphQL timeline requests appear here automatically."
              )
              .font(.footnote)
              .foregroundStyle(.secondary)
            }
            .padding(.vertical, 6)
          } else {
            ForEach(displayedCandidates) { candidate in
              Button {
                selectedCandidate = candidate
              } label: {
                HStack(spacing: 10) {
                  VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: candidate.suggestedTitle)
                      .font(.body.weight(.medium))
                      .foregroundStyle(.primary)
                    // The row opens the candidate; its details are values, not links.
                    Text(verbatim: candidate.operationName)
                      .font(.caption.monospaced())
                      .foregroundStyle(.secondary)
                    Text(verbatim: candidate.parameterSummary)
                      .font(.caption2.monospaced())
                      .foregroundStyle(.secondary)
                      .lineLimit(2)
                  }
                  Spacer()
                  Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .accessibilityIdentifier("sniffer-candidate-" + candidate.operationName)
            }
          }
        } header: {
          HStack {
            Text("Captured read queries")
            if !displayedCandidates.isEmpty {
              Text(verbatim: "(\(displayedCandidates.count))")
                .foregroundStyle(.secondary)
            }
            Spacer()
            if !displayedCandidates.isEmpty {
              Button("Clear") { clearCandidates() }
                .font(.caption)
                .accessibilityIdentifier("sniffer-clear")
            }
          }
        } footer: {
          Text(
            "Only read-only GraphQL query parameters are kept. Cookies, headers, tokens, and write operations are stripped automatically."
          )
        }
      }
      .listStyle(.insetGrouped)
    }

    private func presetLabel(_ item: WebTimelineSnifferPreset) -> LocalizedStringKey {
      switch item {
      case .home: "Home"
      case .explore: "Explore"
      case .lists: "Lists"
      case .communities: "Communities"
      case .bookmarks: "Bookmarks"
      }
    }

    private func setupSession() async {
      if let synthetic = model.syntheticCandidates {
        syntheticCandidates = synthetic(preset)
        prepared = true
        return
      }
      guard let context = service.webContext(for: owner),
        let profile = service.browserProfile(for: owner)
      else {
        prepared = true
        return
      }
      await WebSessionCookieBridge.sync(owner: owner, contextID: context, service: service)
      guard !Task.isCancelled, service.webContext(for: owner) == context else { return }
      controller?.stop()
      controller = WebTimelineSnifferController(
        initialPreset: preset,
        contextID: context,
        profile: profile,
        validate: { [weak service] in
          guard let snapshot = service?.current else { return false }
          return snapshot.isAccountVisible(owner.id)
            && snapshot.accounts.contains { $0.reference == owner && $0.status == .ready }
        })
      prepared = true
    }

    private func choosePreset(_ item: WebTimelineSnifferPreset) {
      preset = item
      if let synthetic = model.syntheticCandidates {
        for next in synthetic(item).reversed() {
          if let idx = syntheticCandidates.firstIndex(where: { $0.fingerprint == next.fingerprint })
          {
            syntheticCandidates.remove(at: idx)
          }
          syntheticCandidates.insert(next, at: 0)
        }
      } else {
        controller?.open(item)
      }
    }

    private func reloadCurrentPreset() {
      if let synthetic = model.syntheticCandidates {
        syntheticCandidates = synthetic(preset)
      } else {
        controller?.reload()
      }
    }

    private func clearCandidates() {
      if model.syntheticCandidates != nil {
        syntheticCandidates.removeAll()
      } else {
        controller?.state.clearCandidates()
      }
    }
  }

  private struct SniffedCandidateInspectorView: View {
    let candidate: SniffedTimelineCandidate
    let owner: AccountRef
    let model: CustomTimelinesModel
    let onSaved: (CustomTimelineSource) -> Void

    @State private var title: String
    @State private var pinnedToHome = true
    @State private var preview: SniffedTimelinePreview?
    @State private var testing = false
    @State private var previewFailed = false
    @State private var saveError: String?
    @State private var saving = false

    init(
      candidate: SniffedTimelineCandidate, owner: AccountRef, model: CustomTimelinesModel,
      onSaved: @escaping (CustomTimelineSource) -> Void
    ) {
      self.candidate = candidate
      self.owner = owner
      self.model = model
      self.onSaved = onSaved
      _title = State(initialValue: candidate.suggestedTitle)
    }

    private var canSave: Bool {
      preview != nil && !testing && !saving && model.owner == owner
        && (try? CustomTimelineSourceValidator.validatedTitle(title)) != nil
    }

    var body: some View {
      Form {
        Section("Source details") {
          TextField("Timeline title", text: $title)
            .accessibilityIdentifier("sniffer-title-field")
          Toggle("Pin to Home", isOn: $pinnedToHome)
            .accessibilityIdentifier("sniffer-pin-home")
        }

        Section("Sanitized query") {
          LabeledContent("Operation") {
            Text(verbatim: candidate.operationName)
              .font(.caption.monospaced())
          }
          LabeledContent("Parameters") {
            Text(verbatim: candidate.parameterSummary)
              .font(.caption.monospaced())
              .foregroundStyle(.secondary)
          }
        }

        Section {
          if testing {
            HStack(spacing: 10) {
              ProgressView()
              Text("Testing timeline read…")
                .foregroundStyle(.secondary)
            }
          } else if let preview {
            Label("Verified URT timeline", systemImage: "checkmark.circle.fill")
              .foregroundStyle(.green)
              .accessibilityIdentifier("sniffer-preview-verified")
            LabeledContent("Decoded page") {
              Text("\(preview.postCount) posts · \(preview.entryCount) entries")
            }
            LabeledContent("Pagination") {
              Text(preview.hasBottomCursor ? "Supports older pages" : "Single snapshot")
            }
            if !preview.sampleAuthors.isEmpty {
              LabeledContent("Sample authors") {
                Text(verbatim: preview.sampleAuthors.joined(separator: ", "))
                  .lineLimit(1)
              }
            }
            ForEach(preview.sampleSnippets.enumerated(), id: \.offset) { _, snippet in
              Text(verbatim: snippet)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            }
          } else if previewFailed {
            Label(
              "This query did not return a URT timeline that Roost can render.",
              systemImage: "exclamationmark.triangle.fill"
            )
            .foregroundStyle(.orange)
            .font(.footnote)
            .accessibilityIdentifier("sniffer-preview-error")
          }
          Button {
            Task { await runPreview() }
          } label: {
            Label("Test read", systemImage: "play.circle")
          }
          .disabled(testing || saving)
          .accessibilityIdentifier("sniffer-test-read")
        } header: {
          Text("Native pipeline preview")
        } footer: {
          if let saveError {
            Text(verbatim: saveError).foregroundStyle(.red)
          } else {
            Text(
              "Roost executes a single read through the account’s native pipeline to verify URT timeline compatibility before saving."
            )
          }
        }
      }
      .navigationTitle("Verify source")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            Task { await saveSource() }
          }
          .disabled(!canSave)
          .accessibilityIdentifier("sniffer-save-source")
        }
      }
      .task(id: candidate.fingerprint) {
        await runPreview()
      }
    }

    private func runPreview() async {
      guard !testing else { return }
      testing = true
      previewFailed = false
      saveError = nil
      do {
        let result = try await model.preview(candidate, owner: owner)
        preview = result
      } catch {
        preview = nil
        previewFailed = true
      }
      testing = false
    }

    private func saveSource() async {
      guard canSave else { return }
      saving = true
      saveError = nil
      do {
        let saved = try await model.create(
          from: candidate, title: title, pinnedToHome: pinnedToHome, owner: owner)
        onSaved(saved)
      } catch CustomTimelineSourceError.sourceLimitReached {
        saveError = String(localized: "Maximum custom timeline sources reached for this account.")
      } catch {
        saveError = String(localized: "Could not save custom timeline source.")
      }
      saving = false
    }
  }
#endif
