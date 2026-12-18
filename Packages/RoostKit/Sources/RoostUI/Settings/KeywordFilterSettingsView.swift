import RoostDomain
import RoostIdentity
import SwiftUI

/// A draft is local to this editor and its captured session. Only a successful queued save
/// replaces the active keywords and normalizes the editor; failed saves keep the draft.
struct KeywordFilterSettingsView: View {
  let filters: FilterRulesModel
  let owner: AccountRef
  let scope: KeywordFilterScope
  @State private var text = ""
  @State private var loaded = false
  @State private var saving = false
  @State private var outcome: FilterRulesModel.KeywordSaveOutcome?
  /// About ten lines of body text, growing with the text size.
  @ScaledMetric(relativeTo: .body) private var editorHeight: CGFloat = 220

  private var editable: Bool {
    filters.owner == owner && filters.state == .ready
      && !filters.unreadableSources.contains(scope.sourceID)
  }
  private var title: String {
    scope == .feed ? String(localized: "Feed keywords") : String(localized: "Reply keywords")
  }
  private var savedText: String { (filters.keywordLists[scope] ?? .empty).text }

  var body: some View {
    ReadingForm {
      Section {
        TextEditor(text: $text)
          .frame(minHeight: editorHeight)
          .overlay(alignment: .topLeading) {
            if text.isEmpty {
              // Set where the editor's first line starts: its text inset and line padding.
              Text("One keyword per line").foregroundStyle(.tertiary)
                .padding(.top, KeywordEditorPlaceholder.top)
                .padding(.leading, KeywordEditorPlaceholder.leading)
                .allowsHitTesting(false).accessibilityHidden(true)
            }
          }
          .autocorrectionDisabled()
          #if os(iOS)
            .textInputAutocapitalization(.never)
          #endif
          .disabled(!editable || saving)
          .accessibilityIdentifier("keyword-editor-\(scope.rawValue)")
      } header: {
        Text("Keywords")
      } footer: {
        SettingsFooterLines {
          Text("Enter one keyword per line. Blank lines and duplicates are ignored.")
          if scope == .feed {
            Text(
              "Hide feed posts whose text or visible quotes contain a keyword, ignoring case. Post details, edit history and hidden replies are not affected. Up to \(KeywordFilterList.maximumKeywords) keywords, \(KeywordFilterList.maximumKeywordScalars) characters each."
            )
          } else {
            Text(
              "Hide replies whose text or visible quotes contain a keyword in post details and hidden replies, ignoring case. The main post and its context stay visible. Up to \(KeywordFilterList.maximumKeywords) keywords, \(KeywordFilterList.maximumKeywordScalars) characters each."
            )
          }
        }
      }
      if let message = message {
        StatusRow(tone: .failure, Text(verbatim: message))
          .accessibilityIdentifier("keyword-save-error-\(scope.rawValue)")
      }
    }
    .navigationTitle(title)
    .savingStatus(saving)
    .toolbar {
      ToolbarItem(placement: .confirmationAction) {
        Button("Save", role: .confirm) {
          saving = true
          let draft = text
          Task { @MainActor in
            let result = await filters.saveKeywords(draft, scope: scope, owner: owner)
            saving = false
            guard filters.owner == owner else { return }
            if case .saved(let list) = result {
              text = list.text
              outcome = nil
            } else {
              outcome = result
            }
          }
        }
        .disabled(!loaded || !editable || saving || filters.saving || text == savedText)
        .accessibilityIdentifier("save-keywords-\(scope.rawValue)")
      }
    }
    .modifier(
      UnsavedBackConfirmation(
        hasChanges: loaded && editable && !saving && text != savedText,
        identifier: "keyword-settings-back")
    )
    .onAppear {
      guard !loaded, filters.owner == owner else { return }
      text = savedText
      loaded = true
    }
    .onChange(of: text) { outcome = nil }
    .onChange(of: filters.owner) {
      text = ""
      outcome = .discarded
    }
    .accessibilityIdentifier("keyword-settings-\(scope.rawValue)")
  }

  private var message: String? {
    if filters.owner != owner { return Self.message(.discarded) }
    if filters.unreadableSources.contains(scope.sourceID) { return Self.message(.unreadable) }
    return outcome.flatMap(Self.message)
  }

  static func message(_ outcome: FilterRulesModel.KeywordSaveOutcome) -> String? {
    switch outcome {
    case .saved: nil
    case .invalid(.tooManyKeywords(let limit)):
      String(localized: "Use at most \(limit) keywords. Nothing was saved.")
    case .invalid(.keywordTooLong(let line, let limit)):
      String(
        localized:
          "The keyword on line \(line) exceeds \(limit) characters. Nothing was saved.")
    case .failed:
      String(localized: "The filters could not be saved. Your previous filters are still applied.")
    case .unreadable:
      String(
        localized:
          "These keywords cannot be read by this version of Roost. They have been kept without changes."
      )
    case .discarded:
      String(localized: "The account changed. Reopen this page to edit its keywords.")
    }
  }
}

/// Where a `TextEditor`'s first line of text starts inside it: UITextView's default text
/// container inset (8) above and its line fragment padding (5) before.
nonisolated enum KeywordEditorPlaceholder {
  static let top: CGFloat = 8
  static let leading: CGFloat = 5
}
