import RoostDomain
import RoostIdentity
import SwiftUI

/// The account's own filter rules. A refused rule is not saved, and the reason says what to
/// change; rule lists from GitHub are listed with the commit they were last verified at.
struct FilterSettingsView: View {
  let filters: FilterRulesModel
  let owner: AccountRef
  private struct Editor: Identifiable {
    let id = UUID()
    let rule: FilterRule?
  }
  @State private var editor: Editor?
  /// Rule lists are fetched and verified again if re-added, so removing one asks first.
  @State private var removingRuleLists: Set<String> = []
  #if os(iOS)
    @State private var editMode = EditMode.inactive
  #endif

  var body: some View {
    ReadingForm {
      switch filters.state {
      case .loading, .idle:
        InlineState(loading: Text("Loading filters…"))
      case .failed:
        Section {
          StatusRow(
            tone: .failure,
            Text("Filters could not be read. Posts are shown without them until they load."),
            retry: RetryAction { filters.retry() })
        }
      case .ready:
        Section {
          NavigationLink("Feed keywords") {
            KeywordFilterSettingsView(filters: filters, owner: owner, scope: .feed)
          }
          .accessibilityIdentifier("open-feed-keywords")
          NavigationLink("Reply keywords") {
            KeywordFilterSettingsView(filters: filters, owner: owner, scope: .replies)
          }
          .accessibilityIdentifier("open-reply-keywords")
        }
        .disabled(filters.owner != owner)
        hardLaborSection
        rulesSection
        bundlesSection
      }
      // The page's own state, last.
      if filters.state == .ready
        && (!filters.unreadableSources.isEmpty || !filters.storedRejections.isEmpty)
        || filters.saveFailed
      {
        Section {
          if filters.state == .ready, !filters.unreadableSources.isEmpty {
            StatusRow(
              tone: .unknown,
              Text("Some filters were saved by a newer version of Roost and are not applied."))
          }
          if filters.state == .ready, !filters.storedRejections.isEmpty {
            StatusRow(
              tone: .failure,
              Text("Some saved filters could not be applied: \(filters.storedRejections.count)."))
          }
          if filters.saveFailed {
            StatusRow(
              tone: .failure,
              Text("The filters could not be saved. Your previous filters are still applied."))
          }
        }
      }
    }
    .navigationTitle("Local filters")
    .savingStatus(filters.saving)
    #if os(iOS)
      .navigationBarTitleDisplayMode(.inline)
    #endif
    .toolbar {
      #if os(iOS)
        ToolbarItem(placement: .primaryAction) {
          EditButton().disabled(
            (filters.local.isEmpty && filters.bundles.isEmpty) || filters.saving
          )
          .secondaryToolbarTool()
          .accessibilityIdentifier("edit-local-filters")
        }
        // Edit and Add are separate actions, each in its own glass.
        ToolbarSpacer(.fixed, placement: .primaryAction)
      #endif
      ToolbarItem(placement: .primaryAction) {
        Button("Add filter", systemImage: "plus") { editor = Editor(rule: nil) }
          .disabled(filters.state != .ready || filters.saving || filters.owner != owner)
          .accessibilityIdentifier("open-add-filter")
      }
    }
    .sheet(item: $editor) { request in
      FilterRuleEditor(filters: filters, owner: owner, rule: request.rule)
    }
    .alert(
      removingRuleLists.count == 1 ? "Remove this rule list?" : "Remove these rule lists?",
      isPresented: Binding(
        get: { !removingRuleLists.isEmpty }, set: { if !$0 { removingRuleLists = [] } }),
      presenting: removingRuleLists.isEmpty ? nil : removingRuleLists
    ) { ids in
      Button("Remove", role: .destructive) {
        for id in ids { filters.removeRuleList(id) }
        removingRuleLists = []
      }.accessibilityIdentifier("rule-list-remove-confirm")
      Button("Cancel", role: .cancel) { removingRuleLists = [] }
    } message: { _ in
      Text("Its rules stop applying. Adding it again reads and verifies the file again.")
    }
    #if os(iOS)
      .environment(\.editMode, $editMode)
      .onChange(of: filters.local.isEmpty && filters.bundles.isEmpty) { _, empty in
        if empty { editMode = .inactive }
      }
    #endif
    .accessibilityIdentifier("filter-settings")
  }

  private var hardLaborSection: some View {
    Section {
      Toggle(
        "Collapse accounts on the hardlabor.ai list",
        isOn: Binding(
          get: { filters.hardLabor.enabled },
          set: { value in
            Task { await filters.setHardLaborEnabled(value, owner: owner) }
          })
      )
      .disabled(
        filters.state != .ready || filters.saving || filters.owner != owner
          || filters.unreadableSources.contains(HardLaborFilterList.sourceID)
      )
      .accessibilityIdentifier("hard-labor-toggle")
      if filters.hardLabor.enabled || !filters.hardLabor.handles.isEmpty
        || filters.hardLaborActivity == .updating || filters.hardLaborStatus != nil
      {
        HStack {
          VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
            Group {
              if let updatedAt = filters.hardLabor.updatedAt, !filters.hardLabor.handles.isEmpty {
                Text(
                  "Accounts: \(filters.hardLabor.handles.count) · Updated \(updatedAt.formatted(date: .abbreviated, time: .shortened))"
                )
              } else if !filters.hardLabor.handles.isEmpty {
                Text("Accounts: \(filters.hardLabor.handles.count)")
              } else if filters.hardLaborActivity == .updating {
                Text("Fetching hardlabor.ai list…")
              } else {
                Text("Not synced yet.")
              }
            }
            .font(.footnote).foregroundStyle(.secondary)
            if let status = filters.hardLaborStatus,
              let message = Self.hardLaborMessage(
                status, hasCachedHandles: !filters.hardLabor.handles.isEmpty)
            {
              StatusRow(
                tone: Self.hardLaborStatusIsError(status) ? .failure : .success,
                Text(verbatim: message)
              )
              .labelStyle(.readingInline)
              .accessibilityIdentifier("hard-labor-status")
            }
          }
          Spacer()
          if filters.hardLaborActivity == .updating {
            ProgressView()
          } else if filters.hardLabor.enabled, filters.canFetchHardLabor {
            Button("Update") { Task { await filters.updateHardLabor() } }
              .buttonStyle(.borderless)
              .disabled(filters.state != .ready || filters.owner != owner)
              .accessibilityIdentifier("update-hard-labor")
          }
        }
      }
    } header: {
      Text("hardlabor.ai list")
    } footer: {
      Text(
        "Collapses posts and replies from accounts on the hardlabor.ai list behind a notice you can tap to show. While on, Roost fetches the public handle list about once a day; nothing from your X account is sent."
      )
    }
  }

  private static func hardLaborStatusIsError(_ outcome: FilterRulesModel.HardLaborOutcome) -> Bool {
    switch outcome {
    case .failed, .saveFailed: true
    case .enabled, .disabled, .updated, .unreadable, .discarded: false
    }
  }

  static func hardLaborMessage(
    _ outcome: FilterRulesModel.HardLaborOutcome, hasCachedHandles: Bool
  ) -> String? {
    switch outcome {
    case .enabled, .disabled, .discarded, .unreadable:
      return nil
    case .updated(let count):
      return String(localized: "Updated (\(count) accounts).")
    case .saveFailed:
      return String(
        localized:
          "The hardlabor.ai list could not be saved. The previous version is still in use.")
    case .failed(let failure):
      let reason: String
      switch failure {
      case .empty:
        reason = String(localized: "hardlabor.ai returned an empty list.")
      case .tooLarge:
        reason = String(localized: "The hardlabor.ai list is larger than 2 MB.")
      case .rateLimited:
        reason = String(
          localized: "hardlabor.ai is limiting requests right now. Try again later.")
      case .network:
        reason = String(
          localized: "hardlabor.ai could not be reached. Check your connection.")
      case .unexpectedResponse:
        reason = String(
          localized: "hardlabor.ai sent a response Roost does not understand.")
      case .cancelled:
        reason = String(localized: "The check was cancelled.")
      }
      return hasCachedHandles
        ? String(localized: "\(reason) The previous version is still in use.") : reason
    }
  }

  private var rulesSection: some View {
    Section("Your filters") {
      if filters.local.isEmpty {
        InlineState(empty: Text("No filters yet"))
      }
      ForEach(filters.local) { rule in
        Button {
          editor = Editor(rule: rule)
        } label: {
          VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
            Text(rule.expression.source).font(.body.monospaced())
            Text(summary(rule)).font(.footnote).foregroundStyle(.secondary)
          }.frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap, alignment: .leading)
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
          .disabled(filters.saving || filters.owner != owner)
          .accessibilityIdentifier("local-filter-rule-" + rule.id)
      }.onDelete { indices in
        filters.remove(Set(indices.map { filters.local[$0].id }))
      }

    }
  }

  private var bundlesSection: some View {
    Section {
      if filters.bundles.isEmpty {
        InlineState(empty: Text("No rule lists yet"))
      }
      ForEach(filters.bundles, id: \.manifest.source.id) { bundle in
        RuleListRow(filters: filters, bundle: bundle)
          .contextMenu {
            Button("Remove rule list", systemImage: "trash", role: .destructive) {
              removingRuleLists = [bundle.manifest.source.id]
            }
          }
      }.onDelete { indices in
        removingRuleLists = Set(indices.map { filters.bundles[$0].manifest.source.id })
      }.deleteDisabled(filters.saving || filters.owner != owner)
      if filters.canFetchRuleLists {
        NavigationLink("Add rule list") { AddRuleListView(filters: filters, owner: owner) }
          .disabled(filters.saving || filters.owner != owner)
          .accessibilityIdentifier("open-add-rule-list")
      }
    } header: {
      Text("Rule lists")
    } footer: {
      Text(
        "A rule list is a file in a public GitHub repository, read at a fixed commit. If a check fails, the version in use stays."
      )
    }
  }

  private func summary(_ rule: FilterRule) -> String {
    let kind =
      rule.expression.kind == .keyword
      ? String(localized: "Words") : String(localized: "Pattern")
    let action =
      rule.action == .hide ? String(localized: "hides") : String(localized: "collapses")
    let scope =
      rule.fields == .text
      ? String(localized: "post text") : String(localized: "text, names and usernames")
    return "\(kind) · \(action) · \(scope)"
  }

  static func message(_ rejection: FilterRuleRejection) -> String {
    switch rejection {
    case .empty: String(localized: "Enter a word, phrase or pattern.")
    case .matchesEmptyText:
      String(localized: "This pattern can match empty text, so it would hide every post.")
    case .unsupported(let construct, let offset):
      String(
        localized:
          "“\(construct)” at position \(offset + 1) means different things in different apps. Rewrite the pattern without it."
      )
    case .invalidSyntax(let offset):
      String(localized: "The pattern is incomplete or malformed near position \(offset + 1).")
    case .tooComplex:
      String(
        localized:
          "The pattern is too long or repeats a repetition, which could make filtering slow.")
    case .duplicateIdentity: String(localized: "This filter already exists.")
    }
  }
}

private struct FilterRuleEditor: View {
  let filters: FilterRulesModel
  let owner: AccountRef
  let rule: FilterRule?
  @Environment(\.dismiss) private var dismiss
  @State private var text: String
  @State private var kind: FilterExpression.Kind
  @State private var ignoresCase: Bool
  @State private var action: FilterAction
  @State private var fields: FilterFields
  @State private var saving = false
  @State private var outcome: FilterRulesModel.RuleSaveOutcome?
  @State private var confirmingDiscard = false

  init(filters: FilterRulesModel, owner: AccountRef, rule: FilterRule?) {
    self.filters = filters
    self.owner = owner
    self.rule = rule
    _text = State(initialValue: rule?.expression.source ?? "")
    _kind = State(initialValue: rule?.expression.kind ?? .keyword)
    _ignoresCase = State(initialValue: rule?.expression.caseInsensitive ?? true)
    _action = State(initialValue: rule?.action ?? .hide)
    _fields = State(initialValue: rule?.fields ?? .text)
  }
  /// The same emptiness rule the compiler applies, so the primary action stays disabled until
  /// there is something to save, like the other add sheets.
  private var isEmpty: Bool {
    kind == .keyword ? text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty : text.isEmpty
  }
  /// Typed text, or anything that differs from the rule as it was opened, asks before closing.
  private var hasChanges: Bool {
    guard let rule else { return !isEmpty }
    return text != rule.expression.source || kind != rule.expression.kind
      || ignoresCase != rule.expression.caseInsensitive || action != rule.action
      || fields != rule.fields
  }
  var body: some View {
    NavigationStack {
      ReadingForm {
        Section {
          TextField(
            kind == .keyword ? String(localized: "Word or phrase") : String(localized: "Pattern"),
            text: $text
          )
          .autocorrectionDisabled()
          #if os(iOS)
            .textInputAutocapitalization(.never)
          #endif
          .accessibilityIdentifier("filter-text")
          Picker("Match", selection: $kind) {
            Text("Words").tag(FilterExpression.Kind.keyword)
            Text("Pattern").tag(FilterExpression.Kind.pattern)
          }.categoryPickerStyle().accessibilityIdentifier("filter-kind")
          Toggle("Ignore case", isOn: $ignoresCase)
          Toggle(
            "Also match names and usernames",
            isOn: Binding(
              get: { !fields.intersection([.authorName, .authorHandle]).isEmpty },
              set: { fields = $0 ? .all : .text }))
          Picker("When matched", selection: $action) {
            Text("Hide the post").tag(FilterAction.hide)
            Text("Collapse with a notice").tag(FilterAction.warn)
          }
        } footer: {
          if kind == .pattern {
            // What it is and an example first; the supported syntax after. The example is
            // checked in FilterRuleTests.
            Text(
              "A pattern is a regular expression, for matching more than one spelling. For example, colou?r matches “color” and “colour”. Supported: ., ^, $, [ranges], \\d \\w \\s, groups, | and repeats."
            )
          }
        }.disabled(saving)
        if let rejection = filters.rejection {
          StatusRow(tone: .failure, Text(verbatim: FilterSettingsView.message(rejection)))
            .accessibilityIdentifier("filter-rejection")
        }
        if outcome == .failed || outcome == .discarded {
          StatusRow(
            tone: .failure,
            Text("The filters could not be saved. Your previous filters are still applied."))
        } else if outcome == .changed {
          StatusRow(
            tone: .failure, Text("This filter changed. Close and reopen it before editing."))
        }
      }
      .navigationTitle(
        rule == nil ? String(localized: "Add filter") : String(localized: "Edit filter")
      )
      .savingStatus(saving)
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          ModalCloseButton {
            if hasChanges { confirmingDiscard = true } else { dismiss() }
          }.disabled(saving)
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(
            rule == nil ? String(localized: "Add") : String(localized: "Save"), role: .confirm
          ) {
            saving = true
            Task {
              outcome = await filters.saveRule(
                FilterExpression(kind: kind, source: text, caseInsensitive: ignoresCase),
                action: action, fields: fields, replacing: rule, owner: owner)
              saving = false
              if outcome == .saved { dismiss() }
            }
          }
          .disabled(
            saving || isEmpty || filters.saving || filters.state != .ready
              || filters.owner != owner
          )
          .accessibilityIdentifier(rule == nil ? "add-filter" : "save-filter")
        }
      }
      .interactiveDismissDisabled(saving || hasChanges)
      .alert("Discard changes?", isPresented: $confirmingDiscard) {
        Button("Discard changes", role: .destructive) { dismiss() }
        Button("Keep editing", role: .cancel) {}
      }
      .onChange(of: text) {
        filters.clearRejection()
        outcome = nil
      }
      .onChange(of: kind) {
        filters.clearRejection()
        outcome = nil
      }
      .onAppear { filters.clearRejection() }
    }
  }
}
