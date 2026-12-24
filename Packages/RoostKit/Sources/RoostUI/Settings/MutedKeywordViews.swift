import Foundation
import RoostDomain
import RoostIdentity
import SwiftUI

struct MutedKeywordsView: View {
  let model: MutedKeywordsModel
  let owner: AccountRef
  private struct Editor: Identifiable {
    let id = UUID()
    let word: MutedKeyword?
  }
  @State private var editor: Editor?
  var body: some View {
    ReadingList {
      if let receipt = model.receipt {
        Section("Check an unknown change") {
          Text(verbatim: receipt.intent.keyword)
          Text(
            "Read the list, then choose how to resolve this change. Roost will not send it again.")
          Button("Read again") { Task { await model.load() } }
            .disabled(model.loading || model.busy).accessibilityIdentifier("x-keywords-reconcile")
          if model.loading || model.busy {
            StatusRow(working: Text("Checking current X settings…"))
              .accessibilityIdentifier("x-keywords-recovery-loading")
          } else if model.failed {
            StatusRow(tone: .failure, Text("Could not read X muted words."))
              .accessibilityIdentifier("x-keywords-recovery-read-error")
          } else if !model.recoveryReadReady {
            StatusRow(
              tone: .unknown, Text("Read the X list before deciding how to resolve this change.")
            )
            .accessibilityIdentifier("x-keywords-recovery-needs-read")
          } else if model.identityConflict {
            StatusRow(
              tone: .unknown,
              Text(
                "The X list conflicts with this change. Check the words on X before continuing.")
            )
            .accessibilityIdentifier("x-keywords-recovery-conflict")
          } else if model.needsReview {
            StatusRow(
              tone: .unknown,
              Text(
                "Muted word history is full. Refresh the X list and check these words before changing them."
              ))
          } else if model.canResolveAbsence {
            Button("I checked: no word was created") {
              Task { await model.resolve(candidateID: nil) }
            }
            .disabled(model.loading || model.busy || !model.recoveryReadReady)
            .accessibilityIdentifier("x-keywords-no-creation")
          } else if let word = model.currentXCandidate {
            Text("Current X settings")
            MutedKeywordExpiry(word: word)
            ForEach(word.surfaces ?? [], id: \.self) { value in
              if let surface = MutedKeywordSurface(rawValue: value) { Text(surface.title) }
            }
            Text(
              word.options?.contains("exclude_following_accounts") == true
                ? "Only people you do not follow" : "From anyone")
            Button("Use current X settings") {
              Task { await model.resolve(candidateID: word.id) }
            }
            .accessibilityIdentifier("x-keywords-use-current-x")
            Text(
              "This clears the record kept on this device without changing X. To edit this word, start a new change."
            )
          } else if let word = model.adoptionCandidate {
            Button("Use this X word") { Task { await model.resolve(candidateID: word.id) } }
              .disabled(model.loading || model.busy || !model.recoveryReadReady)
              .accessibilityIdentifier("x-keywords-adopt")
          } else {
            StatusRow(
              tone: .unknown,
              Text(
                "X has not returned enough information to confirm this change. Read again to check."
              )
            )
            .accessibilityIdentifier("x-keywords-recovery-incomplete")
          }
        }
      }
      Section {
        if model.loaded, model.words.isEmpty {
          InlineState(empty: Text("No X muted words yet"))
            .accessibilityIdentifier("x-keywords-empty")
        } else if !model.loaded, canRetry, !model.failed {
          // Before the first read, or after one that stopped: what reads it sits on the status.
          StatusRow(tone: .unknown, Text("X muted words unknown"), retry: retry("Read again"))
        }
        ForEach(model.loaded ? model.words : []) { word in
          Button {
            editor = Editor(word: word)
          } label: {
            HStack(spacing: ReadingStyle.columnSpacing) {
              VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
                Text(verbatim: word.keyword)
                MutedKeywordExpiry(word: word).font(.footnote).foregroundStyle(.secondary)
              }
              .frame(maxWidth: .infinity, alignment: .leading)
              Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .frame(minHeight: ReadingStyle.minimumTap)
            .contentShape(Rectangle())
          }.buttonStyle(.plain).disabled(!model.writable || !word.writable)
            .accessibilityIdentifier("x-keyword-" + word.id)
        }
      } header: {
        // The page's title says it, unless an unresolved change sits above the words.
        if model.receipt != nil { Text("X muted words") }
      } footer: {
        Text(
          "X settings affect notifications and other X clients. Local filters stay on this device."
        )
        .accessibilityIdentifier("x-keywords-source")
      }
      // The page's own state, last. One retry: on the failed read, else on the full history.
      Section {
        NotificationWriteStatus(
          outcome: model.result?.outcome, dispatched: model.result?.dispatched ?? false)
        if model.loading { StatusRow(working: Text("Loading…")) }
        if model.failed {
          StatusRow(
            tone: .failure, Text("Could not read X muted words."),
            retry: canRetry ? retry("Retry") : nil
          )
          .accessibilityIdentifier("x-keywords-read-error")
        }
        if model.needsReview {
          StatusRow(
            tone: .unknown,
            Text(
              "Muted word history is full. Refresh the X list and check these words before changing them."
            ),
            retry: canRetry && !model.failed ? retry("Read again") : nil
          )
          .accessibilityIdentifier("x-keywords-capacity")
        }
        if model.identityConflict {
          StatusRow(
            tone: .unknown,
            Text("The X list conflicts with this change. Check the words on X before continuing.")
          )
          .accessibilityIdentifier("x-keywords-identity-conflict")
        }
      }
    }.navigationTitle("X muted words")
      .task(id: owner) {
        guard !Task.isCancelled else { return }
        await model.loadIfNeeded()
      }
      .refreshable { await model.load() }
      .toolbar {
        ToolbarItem(placement: .primaryAction) {
          Button("Add X muted word", systemImage: "plus") { editor = Editor(word: nil) }
            .disabled(!model.writable).accessibilityIdentifier("x-keywords-add")
        }
      }
      .sheet(item: $editor) { request in
        NavigationStack { MutedKeywordEditor(model: model, target: request.word) }
      }
  }
}
extension MutedKeywordsView {
  fileprivate var canRetry: Bool {
    !model.loading && model.receipt == nil
      && (!model.loaded || model.failed || model.needsReview)
  }
  fileprivate func retry(_ title: LocalizedStringKey) -> RetryAction {
    RetryAction(title: title, disabled: model.busy, identifier: "x-keywords-refresh") {
      Task { await model.load() }
    }
  }
}
/// The expired note appears at the word's deadline: one wake-up, not a periodic redraw.
struct MutedKeywordExpiry: View {
  let word: MutedKeyword
  @State private var now = Date.now
  var body: some View {
    if word.expiryKnown {
      if let until = word.validUntil {
        let date = Date(timeIntervalSince1970: Double(until) / 1000)
        VStack(alignment: .leading) {
          ReadingDate(date: date, exact: true, includesTime: true)
            .accessibilityIdentifier("x-keyword-expiry-date")
          if date <= now {
            Text("Expired on X; refresh to check").accessibilityIdentifier("x-keyword-expired")
          }
        }
        .task(id: date) {
          now = .now
          let delay = date.timeIntervalSince(now)
          guard delay > 0 else { return }
          try? await Task.sleep(for: .seconds(delay))
          if !Task.isCancelled { now = .now }
        }
      } else {
        Text("Until you unmute the word").accessibilityIdentifier("x-keyword-forever")
      }
    } else {
      Text("Expiration unknown").accessibilityIdentifier("x-keyword-expiry-unknown")
    }
  }
}
struct MutedKeywordEditor: View {
  let model: MutedKeywordsModel
  let target: MutedKeyword?
  @Environment(\.dismiss) private var dismiss
  @State private var keyword = ""
  @State private var surfaces = Set(MutedKeywordSurface.allCases)
  @State private var excludeFollowing = true
  @State private var duration: MutedKeywordDuration? = .forever
  @State private var initialized = false
  @State private var confirmDelete = false
  @State private var confirmingDiscard = false
  /// A typed new word, or a changed existing one, asks before closing.
  private var unsaved: Bool {
    target == nil
      ? !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      : initialized && hasChanges
  }
  private var intent: MutedKeywordIntent {
    MutedKeywordIntent(
      keyword: target?.keyword ?? keyword.trimmingCharacters(in: .whitespacesAndNewlines),
      surfaces: MutedKeywordSurface.allCases.filter { surfaces.contains($0) },
      excludeFollowing: excludeFollowing, duration: duration)
  }
  private var hasChanges: Bool {
    guard let target else { return true }
    let changesExpiry = duration.map { $0 != .forever || target.validUntil != nil } ?? false
    return changesExpiry || intent.wireSurfaces != target.surfaces?.sorted()
      || intent.wireOptions != target.options?.sorted()
  }
  var body: some View {
    ReadingForm {
      Section {
        TextField("Word or phrase", text: $keyword).disabled(target != nil || !model.writable)
          .accessibilityIdentifier("x-keyword-text")
      } footer: {
        if model.discouraged.contains(keyword.trimmingCharacters(in: .whitespacesAndNewlines)) {
          Text("X recommends choosing a more specific word.").accessibilityIdentifier(
            "x-keyword-discouraged")
        }
      }
      Section("Mute from") {
        ForEach(MutedKeywordSurface.allCases, id: \.self) { surface in
          Toggle(
            surface.title,
            isOn: Binding(
              get: { surfaces.contains(surface) },
              set: {
                if $0 { surfaces.insert(surface) } else { surfaces.remove(surface) }
              })
          ).accessibilityIdentifier("x-keyword-surface-" + surface.rawValue)
        }
      }.disabled(!model.writable)
      Section {
        Toggle("Only people you do not follow", isOn: $excludeFollowing)
          .accessibilityIdentifier("x-keyword-exclude-following")
      }.disabled(!model.writable)
      Section {
        if let target { MutedKeywordExpiry(word: target) }
        Picker("Duration", selection: $duration) {
          if target != nil {
            Text("Keep current expiration").tag(Optional<MutedKeywordDuration>.none)
          }
          ForEach(MutedKeywordDuration.allCases, id: \.self) { value in
            Text(value.title(extending: target?.validUntil != nil)).tag(Optional(value))
          }
        }.accessibilityIdentifier("x-keyword-duration")
      } footer: {
        if target?.validUntil != nil {
          Text("Additional time is added to the current expiration.")
        } else if target != nil {
          Text("For a permanent word, a selected period starts when you save.")
        }
      }.disabled(!model.writable)
      Section {
        if target != nil {
          Button("Delete X muted word", role: .destructive) { confirmDelete = true }
            .disabled(!model.writable).accessibilityIdentifier("x-keyword-delete")
        }
        NotificationWriteStatus(
          outcome: model.result?.outcome, dispatched: model.result?.dispatched ?? false)
      }
    }.navigationTitle(
      target == nil ? String(localized: "Add X muted word") : String(localized: "Edit X muted word")
    )
    #if os(iOS)
      .navigationBarTitleDisplayMode(.inline)
    #endif
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        ModalCloseButton {
          if unsaved { confirmingDiscard = true } else { dismiss() }
        }.disabled(model.busy)
          .accessibilityIdentifier("x-keyword-cancel")
      }
      ToolbarItem(placement: .confirmationAction) {
        ModalConfirmButton {
          Task {
            await model.change(target == nil ? .create : .update, intent: intent, target: target)
            if case .confirmed = model.result?.outcome { dismiss() }
          }
        } label: {
          if model.busy {
            ProgressView().controlSize(.small)
          } else {
            Text("Save")
          }
        }
        .disabled(!model.writable || !hasChanges || (try? intent.validate()) == nil)
        .accessibilityIdentifier("x-keyword-save")
      }
    }
    .interactiveDismissDisabled(model.busy || unsaved)
    .alert("Discard changes?", isPresented: $confirmingDiscard) {
      Button("Discard changes", role: .destructive) { dismiss() }
      Button("Keep editing", role: .cancel) {}
    }
    .onAppear {
      guard !initialized else { return }
      initialized = true
      if let target {
        keyword = target.keyword
        surfaces = Set((target.surfaces ?? []).compactMap(MutedKeywordSurface.init(rawValue:)))
        excludeFollowing = target.options?.contains("exclude_following_accounts") == true
        duration = nil
      }
    }
    .confirmationDialog(
      "Delete this word from X?", isPresented: $confirmDelete, titleVisibility: .visible
    ) {
      Button("Delete", role: .destructive) {
        Task {
          await model.change(.destroy, intent: intent, target: target)
          if model.result?.outcome == .confirmed(.readBack) { dismiss() }
        }
      }.accessibilityIdentifier("x-keyword-delete-confirm")
    }
  }
}
extension MutedKeywordSurface {
  var title: LocalizedStringKey {
    switch self {
    case .homeTimeline: "Home timeline"
    case .notifications: "Notifications"
    case .tweetReplies: "Post replies"
    }
  }
}
extension MutedKeywordDuration {
  func title(extending: Bool) -> LocalizedStringKey {
    switch self {
    case .forever: "Until you unmute the word"
    case .day: extending ? "Extend by 24 hours" : "24 hours"
    case .week: extending ? "Extend by 7 days" : "7 days"
    case .month: extending ? "Extend by 30 days" : "30 days"
    }
  }
}
