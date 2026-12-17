#if canImport(UIKit)
  import Foundation
  import Observation
  import RoostDomain
  import RoostIdentity
  import RoostApplication
  import SwiftUI
  import UIKit

  struct UnsentEditorSelection: Identifiable {
    let owner: AccountRef
    let id = UUID()
    var post: UnsentPost?
    var local: Draft?
    let kind: UnsentKind
  }

  struct UnsentDeletion {
    let owner: AccountRef
    let targets: [UnsentPost]
    var title: LocalizedStringKey {
      Self.title(count: targets.count, kind: targets.first?.kind)
    }
    static func title(count: Int, kind: UnsentKind?) -> LocalizedStringKey {
      guard count == 1 else { return "Delete these X drafts or scheduled posts?" }
      return kind == .scheduled ? "Delete this scheduled post?" : "Delete this X draft?"
    }
  }

  @MainActor @Observable final class UnsentDraftPresentation {
    var editor: UnsentEditorSelection?
    var deletion: UnsentDeletion?
    func reset() {
      editor = nil
      deletion = nil
    }
  }

  /// The permanent drafts-page host owns presentation and loading, even when a section is offscreen.
  struct UnsentDraftPresentationModifier: ViewModifier {
    let model: UnsentPostsModel?
    @Bindable var presentation: UnsentDraftPresentation
    func body(content: Content) -> some View {
      content
        .sheet(item: $presentation.editor) { selection in
          if let model, model.owner == selection.owner {
            UnsentEditorView(
              model: model, post: selection.post, local: selection.local, kind: selection.kind)
          }
        }
        .alert(
          presentation.deletion?.title ?? "Delete these X drafts or scheduled posts?",
          isPresented: Binding(
            get: { presentation.deletion != nil },
            set: { if !$0 { presentation.deletion = nil } }),
          presenting: presentation.deletion
        ) { selection in
          Button("Delete", role: .destructive) {
            presentation.deletion = nil
            guard let model, selection.owner == model.owner else { return }
            Task { await model.delete(selection.targets) }
          }.accessibilityIdentifier("unsent-delete-confirm")
          Button("Cancel", role: .cancel) { presentation.deletion = nil }
        } message: { selection in
          if selection.targets.count > 1 { Text("Only the objects you selected are deleted.") }
        }
        .task(id: model?.owner) { await model?.load(recover: true) }
        .onChange(of: model?.owner) { presentation.reset() }
    }
  }

  struct UnsentDraftSections: View {
    let model: UnsentPostsModel
    var attachments: (any AttachmentStoring)? = nil
    @State private var removingCopy: Draft?
    @State private var selected: Set<String> = []
    @State private var selecting = false
    @Bindable var presentation: UnsentDraftPresentation
    /// The copy's text, or a summary of what it carries when it has none.
    private func copyTitle(_ draft: Draft) -> String {
      let text = draft.unsent?.content.text ?? draft.text
      if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
      return draft.attachments.isEmpty
        ? String(localized: "Empty copy")
        : String(localized: "Attachments: \(draft.attachments.count)")
    }
    var body: some View {
      Section("X drafts") {
        // New X drafts start from the Drafts "New" menu; this row only manages the list.
        if !model.xDrafts.isEmpty {
          Button {
            selecting.toggle()
            selected = []
          } label: {
            Text(selecting ? "Done selecting" : "Select drafts").fullWidthTapTarget()
          }
          .accessibilityIdentifier("x-drafts-select")
        }
        ForEach(model.xDrafts) { post in row(post) }
        if selecting, !selected.isEmpty {
          Button(role: .destructive) {
            presentation.deletion = UnsentDeletion(
              owner: model.owner, targets: model.xDrafts.filter { selected.contains($0.id) })
          } label: {
            Text("Delete selected X drafts").fullWidthTapTarget()
          }
          .accessibilityIdentifier("x-drafts-delete-selected")
        }
        if model.loaded && model.xDrafts.isEmpty && !model.loading && !model.failed {
          InlineState(empty: Text("No X drafts yet"))
        }
      }
      .onChange(of: model.xDrafts.map(\.id)) {
        selected.formIntersection(model.xDrafts.map(\.id))
        if model.xDrafts.isEmpty { selecting = false }
      }
      // The drafts list uses borderless buttons, so single-action rows widen their own target.
      Section("Scheduled posts") {
        ForEach(model.scheduled) { post in row(post) }
        if model.loaded && model.scheduled.isEmpty && !model.loading && !model.failed {
          InlineState(empty: Text("No scheduled posts yet"))
        }
      }
      if !model.localCopies.isEmpty {
        Section("On-device copies of X draft and schedule actions") {
          ForEach(model.localCopies) { draft in
            Button {
              guard let receipt = draft.unsent else { return }
              presentation.editor = UnsentEditorSelection(
                owner: model.owner, post: receipt.targets.first, local: draft,
                kind: receipt.operation.kind)
            } label: {
              Text(copyTitle(draft)).lineLimit(3).fullWidthTapTarget()
            }
            .foregroundStyle(.primary).accessibilityIdentifier(
              "unsent-local-" + draft.id.uuidString
            )
            // A copy is only a local record, so it can be removed like a local draft.
            .swipeActions {
              if attachments != nil {
                Button("Delete", role: .destructive) { removingCopy = draft }
              }
            }
            .contextMenu {
              if attachments != nil {
                Button("Delete local copy", systemImage: "trash", role: .destructive) {
                  removingCopy = draft
                }
              }
            }
          }
        }
        .alert(
          "Delete this local copy?",
          isPresented: Binding(
            get: { removingCopy != nil }, set: { if !$0 { removingCopy = nil } }),
          presenting: removingCopy
        ) { draft in
          Button("Delete local copy", role: .destructive) {
            removingCopy = nil
            guard let attachments else { return }
            Task { _ = await model.deleteLocalCopy(draft, attachments: attachments) }
          }
          Button("Cancel", role: .cancel) { removingCopy = nil }
        } message: { _ in
          Text("Only the copy on this device is removed. Nothing changes on X.")
        }
      }
      if model.loading {
        InlineState(loading: Text("Loading…")).accessibilityIdentifier("unsent-loading")
      }
      if model.failed {
        Section {
          StatusRow(
            tone: .failure,
            Text("X drafts or scheduled posts could not be read. Existing content is kept."),
            retry: RetryAction(title: "Read again", identifier: "unsent-retry-read") {
              Task { await model.load(recover: true) }
            }
          )
          .accessibilityElement(children: .contain)
          .accessibilityIdentifier("unsent-read-error")
        }
      }
      if model.actionFailed {
        Section {
          StatusRow(
            tone: .failure, Text("The action could not be completed. Your content is kept.")
          )
          .accessibilityIdentifier("unsent-action-error")
        }
      }
      ForEach(model.tasks.filter { $0.outcome != .confirmed }) { task in
        Section { UnsentTaskStatus(model: model, snapshot: task) }
      }

    }
    private func row(_ post: UnsentPost) -> some View {
      HStack {
        Button {
          if selecting && post.kind == .draft {
            if !selected.insert(post.id).inserted { selected.remove(post.id) }
          } else {
            presentation.editor = UnsentEditorSelection(
              owner: model.owner, post: post, kind: post.kind)
          }
        } label: {
          HStack {
            if selecting && post.kind == .draft {
              Image(systemName: selected.contains(post.id) ? "checkmark.circle.fill" : "circle")
            }
            UnsentRow(post: post).frame(maxWidth: .infinity, alignment: .leading)
            if model.deletingIDs.contains(post.id) {
              StatusRow(working: Text("Deleting…")).fixedSize()
            }
          }.padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap, alignment: .leading)
            .contentShape(Rectangle())
        }.foregroundStyle(.primary)
          .accessibilityIdentifier((post.kind == .draft ? "x-draft-" : "scheduled-post-") + post.id)
        if !selecting || post.kind == .scheduled {
          Menu {
            Button("Save a local copy", systemImage: "square.and.arrow.down") {
              Task {
                _ = await model.saveLocalCopy(
                  content: post.content, source: post, kind: post.kind,
                  date: post.executeAt ?? .now)
              }
            }.disabled(model.busy)
              .accessibilityIdentifier("unsent-row-copy-" + post.id)
            Button("Delete", systemImage: "trash", role: .destructive) {
              presentation.deletion = UnsentDeletion(owner: model.owner, targets: [post])
            }.disabled(
              post.kind == .scheduled
                && (post.state != .scheduled || post.executeAt.map { $0 <= Date() } != false)
            )
            .accessibilityIdentifier("unsent-row-delete-" + post.id)
          } label: {
            Label("More", systemImage: "ellipsis").labelStyle(.iconOnly)
              .minimumTapTarget()
          }.accessibilityIdentifier("unsent-row-actions-" + post.id)
        }
      }.buttonStyle(.borderless)
        .listRowInsets(
          EdgeInsets(
            top: 0, leading: ReadingStyle.pageInset, bottom: 0, trailing: ReadingStyle.pageInset))
    }
  }

  struct UnsentRow: View {
    let post: UnsentPost
    var body: some View {
      VStack(alignment: .leading, spacing: 5) {
        Text(post.content.text ?? String(localized: "Post text unavailable")).lineLimit(3)
        if post.content.hasMedia || post.content.hasUnknownMedia {
          Label("Contains X media", systemImage: "photo")
        }
        if let parts = post.content.thread, !parts.isEmpty {
          Text("Thread with \(parts.count + 1) posts")
        }
        if let date = post.executeAt {
          ReadingDate(date: date, exact: true, includesTime: true)
          Text(ScheduleTime.zoneDescription(for: date)).font(.caption)
        } else if let date = post.savedAt {
          ReadingDate(date: date, exact: true, includesTime: true)
            .font(.caption).foregroundStyle(.secondary)
        }
        if post.kind == .scheduled && post.state != .scheduled {
          Text("Unknown schedule state").foregroundStyle(.secondary)
        }
      }.multilineTextAlignment(.leading)
    }
  }

  struct UnsentEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.readingAccount.composerAccount) private var account
    @Environment(\.readingDisplay) private var display
    let model: UnsentPostsModel
    let post: UnsentPost?
    let kind: UnsentKind
    @State private var local: Draft?
    @State private var content: UnsentContent
    @State private var date: Date
    @State private var snapshot: UnsentTaskSnapshot?
    @State private var zoneRevision = UUID()
    @State private var discarding = false
    @State private var deleting = false
    @State private var operation: LocalizedStringKey = "Saving…"
    /// The thread part with the keyboard; nil while the first post has it.
    @State private var focusedThreadPart: UUID?
    private let original: UnsentContent
    @State private var originalDate: Date
    @State private var scheduleRange = ScheduleTime.range(now: .now)
    /// One identity per thread part; see `UnsentThreadSection`.
    @State private var threadPartIDs: [UUID]
    @State private var metricsBox = LazyStateBox<UnsentEditorMetrics>()
    private var metrics: UnsentEditorMetrics { metricsBox.value }
    init(model: UnsentPostsModel, post: UnsentPost?, local: Draft?, kind: UnsentKind) {
      self.model = model
      self.post = post
      self.kind = kind
      let initial = local?.unsent?.content ?? post?.content ?? .text("")
      original = initial
      _content = State(initialValue: initial)
      _threadPartIDs = State(initialValue: (initial.thread ?? []).map { _ in UUID() })
      _local = State(initialValue: local)
      let initialDate =
        local?.unsent?.operation.executeAtSeconds.map {
          Date(timeIntervalSince1970: Double($0))
        } ?? post?.executeAt ?? Date().addingTimeInterval(3600)
      _originalDate = State(initialValue: initialDate)
      _date = State(initialValue: initialDate)
    }
    private var hasChanges: Bool {
      content != original || (kind == .scheduled && date != originalDate)
    }
    private var locked: Bool { local?.unsent?.locksSending == true || model.busy }
    private var editable: Bool {
      content.isRestorable && !locked && (post?.kind != .scheduled || post?.state == .scheduled)
    }
    private var showsPublishAction: Bool {
      guard let post, kind == .draft else { return false }
      return content.isRestorable && content == post.content && !content.hasMedia
        && content.thread?.isEmpty == true
    }
    private var canPublishSavedDraft: Bool { showsPublishAction && editable }
    private var hasRemoteChanges: Bool {
      post.map { !$0.matches(content: content, scheduledAt: kind == .scheduled ? date : nil) }
        ?? true
    }
    private var saveTitle: LocalizedStringKey {
      if kind == .scheduled && post == nil { return "Schedule" }
      return "Save"
    }
    private var saveProgressTitle: LocalizedStringKey {
      kind == .scheduled ? "Scheduling…" : "Saving…"
    }
    var body: some View {
      NavigationStack {
        VStack(spacing: 0) {
          ScrollView {
            editorContent
              .padding(.vertical, ReadingStyle.rowTop).readingColumn()
          }
          .scrollDismissesKeyboard(.interactively)
          .pageStatusBars(edge: .top) {
            if model.busy || snapshot != nil || model.actionFailed
              || model.localCopyResult?.saved == false
            {
              ComposerFeedback {
                if model.busy { StatusRow(working: Text(operation)) }
                if let snapshot { UnsentTaskStatus(model: model, snapshot: snapshot) }
                if model.localCopyResult?.saved == false {
                  StatusRow(tone: .failure, Text("The local copy could not be saved. Try again."))
                    .accessibilityIdentifier("unsent-local-copy-error")
                }
                if model.actionFailed && !hasDetailedFailure {
                  StatusRow(
                    tone: .failure, Text("The action could not be completed. Your content is kept.")
                  )
                  .accessibilityIdentifier("unsent-operation-error")
                }
              }
            }
          }
          // A sibling reserves its actual height above the keyboard so Form rows never sit
          // behind the bottom tools.
          tools
        }
        .background {
          UnsentEditorMetricsObserver(
            metrics: metrics, owner: model.owner, content: content, partIDs: threadPartIDs)
        }
        .onAppear { model.dismissLocalCopyResult() }
        .navigationTitle(editorTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            ModalCloseButton { if hasChanges { discarding = true } else { dismiss() } }
              .disabled(model.busy)
              .accessibilityIdentifier("unsent-close")
          }
          ToolbarItem(placement: .confirmationAction) {
            UnsentEditorPrimaryAction(
              metrics: metrics,
              showsPublishAction: showsPublishAction,
              canPublishSavedDraft: canPublishSavedDraft,
              editable: editable,
              hasRemoteChanges: hasRemoteChanges,
              content: content,
              scheduled: kind == .scheduled,
              date: date,
              partIDs: threadPartIDs,
              saveTitle: saveTitle,
              publishSavedDraft: publishSavedDraft,
              saveToX: saveToX)
          }
        }
        .interactiveDismissDisabled(hasChanges || model.busy)
        .alert(UnsentDeletion.title(count: 1, kind: kind), isPresented: $deleting) {
          Button("Delete", role: .destructive) {
            guard let post else { return }
            operation = "Deleting…"
            Task {
              await model.delete([post])
              if model.last?.outcome == .confirmed { dismiss() }
            }
          }.accessibilityIdentifier("unsent-editor-delete-confirm")
          Button("Cancel", role: .cancel) {}
        }
        .alert("Save your changes?", isPresented: $discarding) {
          Button("Save a local copy") { saveLocalCopy() }.disabled(locked)
          Button("Discard changes", role: .destructive) { dismiss() }
          Button("Keep editing", role: .cancel) {}
        }
        .onReceive(
          NotificationCenter.default.publisher(for: NSNotification.Name.NSSystemTimeZoneDidChange)
        ) { _ in zoneRevision = UUID() }
        .onChange(of: model.owner) { metrics.reset() }
        .onChange(of: threadPartIDs) { metrics.syncThreadPartIDs(threadPartIDs) }
        .onChange(of: model.last) {
          guard let result = model.last, result.id == local?.id else { return }
          snapshot = result
          local = result.draft
          if result.outcome == .confirmed { dismiss() }
        }
      }.accessibilityIdentifier("unsent-editor")
    }
    /// The post editor's container: who is posting, the text in its editor, then the send time,
    /// options and an X thread's parts, each with its avatar and the conversation line.
    private var editorContent: some View {
      VStack(alignment: .leading, spacing: ReadingLayout(display.density).moduleSpacing) {
        if content.thread != nil {
          VStack(alignment: .leading, spacing: 0) {
            ComposerThreadColumn(owner: model.owner) {
              ComposerThreadTitle(owner: model.owner) { EmptyView() }
                .accessibilityLabel(Text("Part \(1)"))
              rootText
            }
            if let parts = content.thread {
              UnsentThreadSection(
                content: $content, partIDs: $threadPartIDs, parts: parts, owner: model.owner,
                editable: editable
              ) { partID, focused in
                if focused {
                  focusedThreadPart = partID
                } else if focusedThreadPart == partID {
                  focusedThreadPart = nil
                }
              }
            }
          }
        } else {
          ComposerAccountHeader(account: account, owner: model.owner)
          rootText
        }
        notes
        if kind == .scheduled { sendTime }
        UnsentDisclosureOptions(content: $content, editable: editable)
        if post != nil, kind == .draft, content.thread?.isEmpty == false {
          Text("You can save this thread here. Publish it on X.")
            .font(.footnote).foregroundStyle(.secondary)
        }
      }
    }

    private var rootText: some View {
      ComposerPlainTextEditor(
        text: Binding(
          get: { content.text ?? "" }, set: { content.fields["status"] = .string($0) }),
        identifier: "unsent-editor-text",
        focusesOnAppear: post == nil && local == nil,
        focusChanged: { if $0 { focusedThreadPart = nil } }
      )
      .disabled(!editable)
    }

    /// What this editor keeps but cannot show, and what it cannot do here.
    @ViewBuilder private var notes: some View {
      if content.hasMedia || content.hasUnknownMedia {
        StatusRow(
          tone: .unknown,
          Text(
            "The media is kept on X. Its preview cannot be fully restored here. Check the media on X before posting."
          )
        )
        .accessibilityIdentifier("unsent-media-unavailable")
      }
      if !content.isRestorable {
        StatusRow(
          tone: .unknown,
          Text(
            "Some content cannot be restored, so it cannot be overwritten. You can keep a local copy."
          ))
      }
      if content.replyTo != nil {
        Text("Reply target kept").font(.footnote).foregroundStyle(.secondary)
      }
      if content.quoteURL != nil {
        Text("Quote target kept").font(.footnote).foregroundStyle(.secondary)
      }
      // This editor sends text only; the post editor's schedule switch takes media.
      if post == nil && kind == .scheduled {
        Text("To schedule photos or video, turn on Schedule in a new post.")
          .font(.footnote).foregroundStyle(.secondary)
          .accessibilityIdentifier("unsent-scheduled-media-hint")
      }
    }

    /// Right under the text, where it is seen first, with the timezone beside the date so both
    /// stay above the keyboard and the tools.
    private var sendTime: some View {
      VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
        ComposerFieldTitle(Text("Send time"))
        DatePicker(
          String(localized: "Date and time"), selection: $date,
          in: scheduleRange, displayedComponents: [.date, .hourAndMinute]
        )
        .frame(minHeight: ReadingStyle.minimumTap)
        .disabled(!editable)
        .reportComposerFrame("unsent-schedule-date")
        .accessibilityIdentifier("unsent-schedule-date")
        Text(ScheduleTime.zoneDescription(for: date))
          .font(.footnote).foregroundStyle(.secondary)
          .reportComposerFrame("unsent-timezone")
          .accessibilityIdentifier("unsent-timezone")
          .id(zoneRevision)
        TimelineView(.periodic(from: .now, by: 1)) { context in
          if (try? ScheduleTime.seconds(date, now: context.date)) == nil {
            StatusRow(tone: .failure, Text("Choose a time within the next 18 months."))
              .accessibilityIdentifier("unsent-schedule-invalid")
          }
        }
      }
    }

    /// The count of the post being written and the secondary actions (the local copy, and
    /// Delete once saved) sit in the bottom tools, as in the post editor, so the bar keeps a
    /// centred title and one action.
    private var tools: some View {
      HStack(spacing: ReadingStyle.columnSpacing) {
        Spacer(minLength: 0)
        if let focusedThreadPart, let parts = content.thread,
          let index = threadPartIDs.firstIndex(of: focusedThreadPart), parts.indices.contains(index)
        {
          UnsentThreadPartRemainingCount(
            metrics: metrics, partID: focusedThreadPart,
            text: parts[index]["status"]?.stringValue ?? "", partIDs: threadPartIDs,
            identifier: "unsent-thread-remaining-\(index)")
        } else {
          UnsentEditorRootRemainingCount(
            metrics: metrics,
            text: content.text ?? "",
            identifier: "unsent-remaining"
          )
        }
        Menu {
          Button("Save a local copy", systemImage: "square.and.arrow.down", action: saveLocalCopy)
            .disabled(locked).accessibilityIdentifier("unsent-save-local")
          if let post {
            Button("Delete", systemImage: "trash", role: .destructive) { deleting = true }
              .disabled(
                locked
                  || (kind == .scheduled
                    && (post.state != .scheduled || post.executeAt.map { $0 <= Date() } != false))
              )
              .accessibilityIdentifier("unsent-delete")
          }
        } label: {
          Label("More", systemImage: "ellipsis").labelStyle(.iconOnly).composerTool()
        }
        .accessibilityShowsLargeContentViewer()
        .accessibilityIdentifier("unsent-actions")
      }
      .composerToolCapsule(identifier: "unsent-tools")
      .reportComposerFrame("unsent-tools")
    }

    /// One post: new or edited, an X draft or a scheduled post.
    private var editorTitle: LocalizedStringKey {
      switch (kind, post == nil) {
      case (.draft, true): "New X draft"
      case (.draft, false): "Edit X draft"
      case (.scheduled, true): "New scheduled post"
      case (.scheduled, false): "Edit scheduled post"
      }
    }
    private var hasDetailedFailure: Bool {
      switch snapshot?.outcome {
      case .notSent?, .refused?: true
      default: false
      }
    }
    private func isDisplaySaveDisabled() -> Bool {
      metrics.isDisplaySaveDisabled(
        editable: editable, hasRemoteChanges: hasRemoteChanges, content: content,
        scheduled: kind == .scheduled, date: date, partIDs: threadPartIDs)
    }
    private func saveToX() {
      guard !isDisplaySaveDisabled() else { return }
      operation = saveProgressTitle
      snapshot = nil
      finishInput()
      Task {
        guard !isDisplaySaveDisabled() else { return }
        if let result = await model.save(
          content: content, source: post, at: kind == .scheduled ? date : nil, local: local)
        {
          snapshot = result
          local = result.draft
          if result.outcome == .confirmed { dismiss() }
        }
      }
    }
    private func saveLocalCopy() {
      operation = "Saving…"
      snapshot = nil
      finishInput()
      Task {
        if let saved = await model.saveLocalCopy(
          content: content, source: post, kind: kind, date: date, existing: local)
        {
          local = saved
          dismiss()
        }
      }
    }
    private func publishSavedDraft() {
      guard post != nil,
        !metrics.isDisplayPublishDisabled(
          canPublish: canPublishSavedDraft, content: content, partIDs: threadPartIDs)
      else { return }
      operation = "Posting…"
      finishInput()
      Task {
        guard let post,
          !metrics.isDisplayPublishDisabled(
            canPublish: canPublishSavedDraft, content: content, partIDs: threadPartIDs)
        else { return }
        snapshot = nil
        if let result = await model.publish(post, local: local) {
          snapshot = result
          local = result.draft
          if result.outcome == .confirmed { dismiss() }
        }
      }
    }
    private func finishInput() {
      UIApplication.shared.sendAction(
        #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
  }

  extension UnsentEligibility {
    func explanation(scheduling: Bool = false) -> String {
      switch self {
      case .supported: ""
      case .poll:
        scheduling
          ? String(
            localized: "Polls cannot be scheduled here. Save this post as an on-device draft.")
          : String(localized: "Save posts with a poll as an on-device draft.")
      case .mediaIntent:
        scheduling
          ? String(
            localized: "Remove photo tags, GIFs or attached source videos to schedule this post.")
          : String(localized: "Remove photo tags, GIFs or attached source videos to save to X.")
      case .replyAudience:
        scheduling
          ? String(localized: "To schedule this post, set replies to Everyone.")
          : String(localized: "To save to X, set replies to Everyone.")
      case .mediaMetadata:
        scheduling
          ? String(
            localized:
              "Scheduling requires unedited JPEG or PNG photos without descriptions or warnings.")
          : String(
            localized:
              "Saving to X requires unedited JPEG or PNG photos without descriptions or warnings.")
      case .unsupportedTarget: String(localized: "Save this post as an on-device draft.")
      case .incomplete: String(localized: "Check the unconfirmed action first.")
      case .scheduleTarget:
        String(localized: "Replies and quotes cannot be scheduled here.")
      }
    }
  }
  /// Scheduling is turned on among the post options.
  struct UnsentScheduleToggle: View {
    let composer: ComposerModel
    let model: UnsentPostsModel
    var body: some View {
      if composer.offersScheduling || composer.scheduleDate != nil {
        Toggle(
          "Schedule",
          isOn: Binding(
            get: { composer.scheduleDate != nil },
            set: { composer.setScheduling($0) })
        ).disabled(composer.mediaIntentLocked || model.busy)
          .frame(minHeight: ReadingStyle.minimumTap)
          .accessibilityIdentifier("composer-schedule")
      }
    }
  }

  /// Once scheduling is on, its date and anything that stops it stay in view under the post
  /// options, with the progress of a move to X.
  struct UnsentComposerSection: View {
    @Environment(\.dismiss) private var dismiss
    let composer: ComposerModel
    let model: UnsentPostsModel
    @State private var scheduleRange = ScheduleTime.range(now: .now)
    private var scheduling: Bool { composer.scheduleDate != nil }
    var body: some View {
      VStack(alignment: .leading, spacing: 8) {
        if let date = composer.scheduleDate {
          DatePicker(
            String(localized: "Date and time"),
            selection: Binding(
              get: { composer.scheduleDate ?? date }, set: { composer.setScheduleDate($0) }),
            in: scheduleRange, displayedComponents: [.date, .hourAndMinute]
          )
          .accessibilityIdentifier("composer-schedule-date")
          Text(ScheduleTime.zoneDescription(for: date))
            .font(.footnote).foregroundStyle(.secondary)
            .accessibilityIdentifier("composer-schedule-timezone")
          TimelineView(.periodic(from: .now, by: 1)) { _ in
            if (try? ScheduleTime.seconds(date, now: .now)) == nil {
              Text("Choose a time within the next 18 months.")
                .accessibilityIdentifier("composer-schedule-invalid")
            }
          }
          if UnsentEligibility.local(composer.unsentCandidate, scheduled: true) != .supported {
            Text(
              UnsentEligibility.local(composer.unsentCandidate, scheduled: true).explanation(
                scheduling: true)
            )
            .font(.footnote).accessibilityIdentifier("composer-unsent-unavailable")
          }
        }
        if let snapshot = model.last, snapshot.id == composer.draft.id {
          UnsentTaskStatus(model: model, snapshot: snapshot)
        }
      }
      .onChange(of: scheduling) {
        if scheduling { scheduleRange = ScheduleTime.range(now: .now) }
      }
      .onChange(of: model.last) {
        guard let result = model.last, result.id == composer.draft.id else { return }
        composer.applyUnsent(result)
        if result.outcome == .confirmed { dismiss() }
      }
    }
  }
#endif
