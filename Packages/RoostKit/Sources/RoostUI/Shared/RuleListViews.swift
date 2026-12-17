import RoostDomain
import RoostIdentity
import RoostPlatform
import SwiftUI

/// One rule list in use: where it comes from, the commit it is pinned to and its last check.
struct RuleListRow: View {
  let filters: FilterRulesModel
  let bundle: VerifiedFilterBundle

  private var id: String { bundle.manifest.source.id }

  var body: some View {
    HStack {
      VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
        if let file = bundle.manifest.github {
          Text(verbatim: "\(file.owner)/\(file.repository)")
          Text(verbatim: file.path).font(.footnote.monospaced()).foregroundStyle(.secondary)
        } else {
          Text(verbatim: id)
        }
        Text("Rules: \(bundle.rules.count) · Commit \(String(bundle.manifest.version.prefix(7)))")
          .font(.footnote).foregroundStyle(.secondary)
        if let status = filters.listStatus[id], let message = Self.message(status) {
          StatusRow(tone: Self.tone(status), Text(message)).labelStyle(.readingInline)
            .accessibilityIdentifier("rule-list-status")
        }
      }
      Spacer()
      if filters.listActivity[id] == .updating {
        ProgressView()
      } else if let file = bundle.manifest.github, !file.pinsCommit, filters.canFetchRuleLists {
        Button("Update") { Task { await filters.updateRuleList(id) } }
          .buttonStyle(.borderless)
          .disabled(filters.state != .ready)
          .accessibilityIdentifier("update-rule-list")
      }
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("rule-list")
  }

  static func tone(_ outcome: FilterRulesModel.RuleListOutcome) -> NoticeTone {
    outcome == .upToDate || outcome == .updated ? .success : .failure
  }

  static func message(_ outcome: FilterRulesModel.RuleListOutcome) -> String? {
    switch outcome {
    case .added, .discarded: nil
    case .updated: String(localized: "Updated to the branch’s latest commit.")
    case .upToDate: String(localized: "Already up to date.")
    case .duplicate: String(localized: "This file is already one of your rule lists.")
    case .saveFailed:
      String(localized: "The rule list could not be saved. The previous version is still in use.")
    case .failed(let failure):
      String(localized: "\(message(failure)) The previous version is still in use.")
    }
  }

  static func message(_ failure: RuleListFailure) -> String {
    switch failure {
    case .lookup(let failure): message(failure)
    case .verification(let failure): message(failure)
    }
  }

  private static func message(_ failure: GitHubLookupFailure) -> String {
    switch failure {
    case .invalidFile: String(localized: "Check the owner, repository, branch and path.")
    case .notFound:
      String(
        localized:
          "GitHub could not find this repository, branch or file. Private repositories are not supported."
      )
    case .notAFile: String(localized: "This path is a folder or a link, not a file.")
    case .empty: String(localized: "This file is empty.")
    case .tooLarge: String(localized: "This file is larger than 2 MB.")
    case .moved:
      String(localized: "GitHub reports that this repository has moved. Enter its current name.")
    case .rateLimited: String(localized: "GitHub is limiting requests right now. Try again later.")
    case .network: String(localized: "GitHub could not be reached. Check your connection.")
    case .unexpectedResponse: String(localized: "GitHub sent a response Roost does not understand.")
    case .cancelled: String(localized: "The check was cancelled.")
    }
  }

  private static func message(_ failure: FilterBundleFailure) -> String {
    switch failure {
    case .invalidManifest:
      String(localized: "GitHub described this file in a way Roost cannot use.")
    case .download: String(localized: "The file could not be downloaded.")
    case .sizeMismatch, .digestMismatch:
      String(localized: "The downloaded file does not match the commit GitHub reported.")
    case .invalidContent: String(localized: "The file is not in the chosen format.")
    case .rejectedRules(let reports):
      if let first = reports.first {
        String(
          localized:
            "Rule “\(first.rule)” cannot be used: \(FilterSettingsView.message(first.reason))"
        )
      } else {
        String(localized: "The file is not in the chosen format.")
      }
    case .cancelled: String(localized: "The check was cancelled.")
    case .superseded: String(localized: "A newer check replaced this one.")
    }
  }
}

/// Adds a rule file from a public GitHub repository. A pasted link fills in the fields; the list
/// is saved only after its commit is pinned and the file is verified.
struct AddRuleListView: View {
  let filters: FilterRulesModel
  let owner: AccountRef
  @Environment(\.dismiss) private var dismiss
  @State private var link = ""
  @State private var repositoryOwner = ""
  @State private var repository = ""
  @State private var reference = "main"
  @State private var path = ""
  @State private var format = FilterRuleBundleManifest.Format.keywordLines
  @State private var checking = false
  @State private var outcome: FilterRulesModel.RuleListOutcome?

  private var file: GitHubRuleFile? {
    GitHubRuleFile(
      owner: repositoryOwner, repository: repository, path: path, reference: reference,
      format: format)
  }

  var body: some View {
    ReadingForm {
      Section {
        TextField("Link to the file on GitHub", text: $link)
          .plainEntry()
          #if os(iOS)
            .keyboardType(.URL)
          #endif
          .onChange(of: link) { _, value in
            guard let parsed = GitHubRuleFile(link: value) else { return }
            repositoryOwner = parsed.owner
            repository = parsed.repository
            reference = parsed.reference
            path = parsed.path
            format = parsed.format
          }
          .accessibilityIdentifier("rule-list-link")
      } footer: {
        Text("Paste a github.com link to fill in the fields below.")
      }
      Section("File") {
        LabeledContent("Owner") {
          TextField("Owner", text: $repositoryOwner, prompt: Text(verbatim: "example"))
            .labeledEntry()
            .accessibilityIdentifier("rule-list-owner")
        }
        LabeledContent("Repository") {
          TextField("Repository", text: $repository, prompt: Text(verbatim: "filters"))
            .labeledEntry()
            .accessibilityIdentifier("rule-list-repository")
        }
        LabeledContent("Branch, tag or commit") {
          TextField("Branch, tag or commit", text: $reference, prompt: Text(verbatim: "main"))
            .labeledEntry()
            .accessibilityIdentifier("rule-list-reference")
        }
        LabeledContent("Path in the repository") {
          TextField(
            "Path in the repository", text: $path, prompt: Text(verbatim: "rules/roost.txt")
          ).labeledEntry()
            .accessibilityIdentifier("rule-list-path")
        }
        Picker("Format", selection: $format) {
          Text("One word or phrase per line").tag(FilterRuleBundleManifest.Format.keywordLines)
          Text("Roost JSON rules").tag(FilterRuleBundleManifest.Format.roostJSON)
        }
        .accessibilityIdentifier("rule-list-format")
      }
      Section {
        if checking { StatusRow(working: Text("Checking the file on GitHub…")) }
        if let outcome, let message = RuleListRow.message(outcome) {
          StatusRow(tone: RuleListRow.tone(outcome), Text(message))
            .accessibilityIdentifier("rule-list-failure")
        }
      } footer: {
        Text(
          "Roost asks GitHub which commit the branch or tag points to, then downloads only this file from that commit and checks its size and Git hash. Nothing from your X account is sent."
        )
      }
    }
    // A short form for a link: going back simply leaves it, without a discard question. Like
    // every pushed editor, it commits from the navigation bar.
    .navigationTitle("Add rule list")
    .toolbar {
      ToolbarItem(placement: .confirmationAction) {
        Button("Add", role: .confirm, action: add)
          .disabled(file == nil || checking || filters.owner != owner)
          .accessibilityIdentifier("add-rule-list")
      }
    }
  }

  private func add() {
    guard let file else { return }
    checking = true
    outcome = nil
    Task {
      let result = await filters.addRuleList(file)
      checking = false
      if result == .added { dismiss() } else { outcome = result }
    }
  }
}

extension View {
  /// Filled-in fields keep a visible label, so the owner and repository are never confused.
  fileprivate func labeledEntry() -> some View {
    plainEntry().multilineTextAlignment(.trailing)
  }

  fileprivate func plainEntry() -> some View {
    self.autocorrectionDisabled()
      #if os(iOS)
        .textInputAutocapitalization(.never)
      #endif
  }
}
