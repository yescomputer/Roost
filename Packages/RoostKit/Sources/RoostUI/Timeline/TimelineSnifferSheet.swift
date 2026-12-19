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
    let owner: AccountRef
    let service: AccountService
    let model: CustomTimelinesModel
    var onSaved: ((CustomTimelineSource) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var preset: WebTimelineSnifferPreset = .explore
    @State private var controller: WebTimelineSnifferController?
    @State private var syntheticCandidates: [SniffedTimelineCandidate] = []
    @State private var prepared = false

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
            ModalCloseButton { dismiss() }
              .accessibilityIdentifier("sniffer-cancel")
          }
          ToolbarItem(placement: .primaryAction) {
            Button("Reload", systemImage: "arrow.clockwise") { reloadCurrentPreset() }
              .labelStyle(.iconOnly)
              .secondaryToolbarTool()
              .accessibilityIdentifier("sniffer-reload")
          }
        }
        .navigationDestination(for: SniffedTimelineCandidate.self) { candidate in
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

    /// The pages to start from, in Home's glass strip: one look for every row of choices that
    /// floats over a page.
    private var presetStrip: some View {
      FeedStrip(
        items: WebTimelineSnifferPreset.allCases.map { item in
          FeedStrip.Item(
            id: item, title: Text(presetLabel(item)),
            identifier: "sniffer-preset-" + item.rawValue)
        },
        selection: Binding(get: { preset }, set: choosePreset)
      )
      .padding(.vertical, ReadingStyle.inlineGap)
    }

    @ViewBuilder private var browserRegion: some View {
      if model.syntheticCandidates != nil {
        VStack(spacing: ReadingStyle.columnSpacing) {
          HStack(spacing: ReadingStyle.componentSpacing) {
            Image(systemName: "lock.fill").foregroundStyle(.secondary)
            Text(verbatim: preset.url.absoluteString)
              .font(.caption.monospaced())
              .foregroundStyle(.secondary)
              .lineLimit(1)
            Spacer()
          }
          .padding(.horizontal, ReadingStyle.pageInset)
          .padding(.top, PageStatusBarMetrics.verticalPadding)
          Spacer()
          Image(systemName: "antenna.radiowaves.left.and.right")
            .font(.largeTitle)
            .foregroundStyle(.secondary)
          Text("Browse X above to find timelines to add")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, ReadingStyle.pageInset)
          Spacer()
        }
        // Where the web page would be: the placeholder fill media and cards use before loading.
        .background(ReadingStyle.placeholderFill)
      } else if let controller {
        let state = controller.state
        if state.failure == .tls {
          WebTLSFailureView(host: state.currentHost)
        } else {
          SnifferWebRepresentable(controller: controller)
            .pageStatusBars(edge: .top) {
              VStack(spacing: 0) {
                PageStatusBar(systemImage: "lock.fill", Text(verbatim: state.currentHost)) {
                  if state.loading { ProgressView().controlSize(.small) }
                }
                .lineLimit(1)
                if state.failure != nil {
                  PageStatusBar(tone: .failure, Text("Page could not be loaded.")) {
                    PageStatusBarButton("Retry", identifier: "sniffer-page-retry") {
                      controller.reload()
                    }
                  }
                }
              }
              .animation(ReadingStyle.motion(reduced: reduceMotion), value: state.failure != nil)
            }
        }
      } else if prepared {
        PageState(
          failure: Text("Browser session unavailable"), systemImage: "globe.badge.chevron.backward",
          description: Text(
            "This account’s isolated browser session is not available on this device.")
        )
      } else {
        PageState(loading: Text("Loading…"))
      }
    }

    private var candidateList: some View {
      ReadingList {
        Section {
          if displayedCandidates.isEmpty {
            PageState(
              empty: Text("No timelines found yet"),
              systemImage: "dot.radiowaves.left.and.right",
              description: Text(
                "Open a list, topic, community or search above. Timelines the page reads appear here."
              ))
          } else {
            ForEach(displayedCandidates) { candidate in
              // A row that opens the candidate: the system's disclosure row and chevron.
              NavigationLink(value: candidate) {
                VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
                  Text(verbatim: candidate.suggestedTitle)
                  // The request's name and parameters, for whoever checks what Roost will read.
                  Text(verbatim: candidate.operationName)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                  Text(verbatim: candidate.parameterSummary)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                }
              }
              .accessibilityIdentifier("sniffer-candidate-" + candidate.operationName)
            }
          }
        } header: {
          HStack {
            if displayedCandidates.isEmpty {
              Text("Timelines found")
            } else {
              Text("Timelines found · \(displayedCandidates.count)")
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
            "Roost keeps only the parameters of requests that read. Cookies, headers, tokens and anything that writes are never kept."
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
      ReadingForm {
        Section("Source details") {
          TextField("Timeline title", text: $title)
            .accessibilityIdentifier("sniffer-title-field")
          Toggle("Pin to Home", isOn: $pinnedToHome)
            .accessibilityIdentifier("sniffer-pin-home")
        }

        // What Roost will send, for whoever wants to check it; the names are X's own.
        Section("Request details") {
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
            StatusRow(working: Text("Reading the timeline…"))
          } else if let preview {
            StatusRow(tone: .success, Text("Roost can show this timeline"))
              .accessibilityIdentifier("sniffer-preview-verified")
            LabeledContent("First page") {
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
            StatusRow(
              tone: .failure,
              Text("This request did not return a timeline Roost can show.")
            )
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
          Text("Preview")
        } footer: {
          if let saveError {
            StatusRow(tone: .failure, Text(verbatim: saveError))
          } else {
            Text(
              "Before saving, Roost reads the timeline once with this account to check that it can show it."
            )
          }
        }
      }
      .navigationTitle("Verify source")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Save", role: .confirm) {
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
