import RoostDomain
import RoostIdentity
import SwiftUI

nonisolated enum ListEditorValidationIssue: Hashable, Sendable {
  case nameStartsWithNumber
  case nameTooLong(overflow: Int)
  case descriptionTooLong(overflow: Int)
}

/// Pure validation state for `ListEditorView`, matching `ListDetails.isValid` UTF-16 limits
/// while keeping an empty or whitespace-only name quiet until the user enters invalid input.
nonisolated struct ListEditorValidation: Equatable, Sendable {
  static let nameLimit = 25
  static let descriptionLimit = 100

  let nameCount: Int
  let descriptionCount: Int
  let nameOverLimit: Bool
  let descriptionOverLimit: Bool
  let nameStartsWithNumber: Bool
  let issues: [ListEditorValidationIssue]

  static func evaluate(_ details: ListDetails) -> Self {
    let nameCount = details.name.utf16.count
    let descriptionCount = details.description.utf16.count
    let nameOverflow = max(0, nameCount - nameLimit)
    let descriptionOverflow = max(0, descriptionCount - descriptionLimit)
    let startsWithNumber = details.name.first?.isNumber == true
    var issues: [ListEditorValidationIssue] = []
    if startsWithNumber {
      issues.append(.nameStartsWithNumber)
    }
    if nameOverflow > 0 {
      issues.append(.nameTooLong(overflow: nameOverflow))
    }
    if descriptionOverflow > 0 {
      issues.append(.descriptionTooLong(overflow: descriptionOverflow))
    }
    return Self(
      nameCount: nameCount,
      descriptionCount: descriptionCount,
      nameOverLimit: nameOverflow > 0,
      descriptionOverLimit: descriptionOverflow > 0,
      nameStartsWithNumber: startsWithNumber,
      issues: issues)
  }
}

#if os(iOS)

  struct ListEditorView: View {
    let owner: AccountRef
    let list: ListSummary?
    let manager: ListManagementModel
    let completed: (ListSummary) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicType
    @Environment(\.socialActions.listAppearance) private var appearance
    @State private var editingBanner = false
    @State private var details: ListDetails
    @State private var ready = false
    @State private var loading = false
    @State private var readProblem: String?
    @State private var confirmingDelete = false
    @State private var confirmingDiscard = false
    @State private var removingBanner = false
    @State private var original: ListDetails
    @State private var recoveryLink = ""

    init(
      owner: AccountRef, list: ListSummary?, manager: ListManagementModel,
      completed: @escaping (ListSummary) -> Void
    ) {
      self.owner = owner
      self.list = list
      self.manager = manager
      self.completed = completed
      let fields = ListDetails(
        name: list?.name ?? "", description: list?.description ?? "",
        isPrivate: list?.isPrivate ?? true)
      details = fields
      original = fields
      // A list summary that names its owner and privacy is editable at once; creation starts
      // ready, and a pending creation receipt is checked without blocking the fields.
      _ready = State(
        initialValue: list.map { $0.isPrivate != nil && $0.ownerID == owner.id.userID } ?? true)
    }
    private var working: Bool { manager.isBusy(list?.id ?? ListManagementModel.creationKey) }
    private var readRetry: RetryAction? {
      guard !ready && !working && !loading else { return nil }
      return RetryAction(disabled: manager.cooldown.waiting, identifier: "list-read-latest") {
        Task { await load() }
      }
    }

    var body: some View {
      NavigationStack {
        Form {
          if loading { StatusRow(working: Text("Reading the latest list…")) }
          if let readProblem {
            StatusRow(tone: .failure, Text(readProblem), retry: readRetry)
          } else if let readRetry {
            Button(readRetry.title, action: readRetry.perform)
              .disabled(readRetry.disabled).accessibilityIdentifier("list-read-latest")
          }
          if manager.error == .uncertainCreation {
            Section {
              Button("Check your lists") {
                Task {
                  if let recovered = await manager.checkOwnedListsForUncertainCreation(
                    matching: details, owner: owner)
                  {
                    completed(recovered)
                    dismiss()
                  }
                }
              }
              .disabled(working || manager.cooldown.waiting)
              .accessibilityIdentifier("list-check-owned")
              Text(
                "Open the list you just created on X, then paste its link. Roost checks its owner and saved details without creating another list."
              )
              TextField("List link", text: $recoveryLink)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                .accessibilityIdentifier("list-create-recovery-link")
              Button("Check creation") {
                guard let id = recoveryID else { return }
                Task {
                  if let recovered = await manager.recoverCreation(id, owner: owner) {
                    completed(recovered)
                    dismiss()
                  }
                }
              }.disabled(recoveryID == nil || working || manager.cooldown.waiting)
            }
          }
          let validation = ListEditorValidation.evaluate(details)
          Section {
            // Each count trails its own field at ordinary sizes and stacks at accessibility sizes
            // so neither the field nor the counter truncates.
            if dynamicType.isAccessibilitySize {
              VStack(alignment: .leading, spacing: 4) {
                TextField("Name", text: $details.name)
                  .accessibilityIdentifier("list-edit-name")
                fieldCount(
                  validation.nameCount, limit: ListEditorValidation.nameLimit,
                  overLimit: validation.nameOverLimit, identifier: "list-edit-name-count")
              }
              VStack(alignment: .leading, spacing: 4) {
                TextField("Description", text: $details.description, axis: .vertical)
                  .lineLimit(3...8).accessibilityIdentifier("list-edit-description")
                fieldCount(
                  validation.descriptionCount, limit: ListEditorValidation.descriptionLimit,
                  overLimit: validation.descriptionOverLimit,
                  identifier: "list-edit-description-count")
              }
            } else {
              HStack(alignment: .firstTextBaseline) {
                TextField("Name", text: $details.name)
                  .accessibilityIdentifier("list-edit-name")
                fieldCount(
                  validation.nameCount, limit: ListEditorValidation.nameLimit,
                  overLimit: validation.nameOverLimit, identifier: "list-edit-name-count")
              }
              HStack(alignment: .lastTextBaseline) {
                TextField("Description", text: $details.description, axis: .vertical)
                  .lineLimit(3...8).accessibilityIdentifier("list-edit-description")
                fieldCount(
                  validation.descriptionCount, limit: ListEditorValidation.descriptionLimit,
                  overLimit: validation.descriptionOverLimit,
                  identifier: "list-edit-description-count")
              }
            }
            Toggle("Private", isOn: $details.isPrivate).accessibilityIdentifier("list-edit-private")
          } footer: {
            VStack(alignment: .leading, spacing: 6) {
              if !validation.issues.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                  ForEach(validation.issues, id: \.self) { issue in
                    StatusRow(tone: .failure, Text(validationMessage(issue)))
                  }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("list-edit-validation")
              }
              Text(
                "Private lists are visible only to you. Public lists can be read by others. Names can’t start with a number."
              )
              .fixedSize(horizontal: false, vertical: true)
            }
          }.disabled(!ready || working)
          if let list, let appearance, list.ownerID == owner.id.userID {
            Section {
              Button("Choose banner photo") { editingBanner = true }
                .disabled(
                  !ready || working || manager.cooldown.waiting
                    || !appearance.canBanner(list.id)
                )
                .accessibilityIdentifier("list-banner-choose")
              // Like the profile banner, removal changes X at once, so it asks first.
              Button("Remove banner", role: .destructive) { removingBanner = true }.disabled(
                manager.cooldown.waiting || !appearance.canBanner(list.id) || !hasCustomBanner
              )
              .accessibilityIdentifier("list-banner-remove")
              ListBannerNotice(listID: list.id, model: appearance)
            } header: {
              Text("List banner")
            } footer: {
              Text("Banner changes take effect immediately. Canceling this form keeps them.")
                .accessibilityIdentifier("list-banner-immediate-notice")
            }
          }
          ListManagementNotice(manager: manager)
          if list != nil {
            Section {
              Button("Delete list", role: .destructive) { confirmingDelete = true }
                .disabled(!ready || working || manager.cooldown.waiting)
                .accessibilityIdentifier("list-edit-delete")
            }
          }
        }
        .navigationTitle(list == nil ? "Create list" : "Edit list")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("Cancel") {
              if ready && details != original { confirmingDiscard = true } else { dismiss() }
            }.disabled(working)
          }
          ToolbarItem(placement: .confirmationAction) {
            Button("Save") { Task { await save() } }
              .primaryConfirmation()
              .disabled(
                !ready || !details.isValid || working || manager.cooldown.waiting
                  || manager.error == .uncertainCreation
                  || (list != nil && details == original)
              )
              .accessibilityIdentifier("list-edit-save")
          }
        }
        .alert(
          list.map { Text("Delete list “\($0.name)”?") } ?? Text("Delete this list?"),
          isPresented: $confirmingDelete
        ) {
          Button("Delete list", role: .destructive) {
            guard let list else { return }
            Task { if await manager.delete(list.id, owner: owner) { dismiss() } }
          }
          Button("Cancel", role: .cancel) {}
        } message: {
          Text("This deletes the list and its member directory from X.")
        }
        .alert("Remove the banner from this list?", isPresented: $removingBanner) {
          Button("Remove banner", role: .destructive) {
            guard let list, let appearance else { return }
            Task { await appearance.changeBanner(nil, id: list.id) }
          }
          Button("Cancel", role: .cancel) {}
        } message: {
          Text("The banner is removed on X right away, even if you cancel this form.")
        }
        .alert(
          "Discard list changes?", isPresented: $confirmingDiscard
        ) {
          Button("Discard changes", role: .destructive) { dismiss() }
          Button("Keep editing", role: .cancel) {}
        }
        .interactiveDismissDisabled(working || (ready && details != original))
        .task(id: owner) { await load() }
        .sheet(isPresented: $editingBanner) {
          if let list, let appearance {
            ListBannerEditor(listID: list.id, owner: owner, model: appearance)
          }
        }
      }
    }

    private func fieldCount(
      _ count: Int, limit: Int, overLimit: Bool, identifier: String
    ) -> some View {
      Text(verbatim: "\(count) / \(limit)")
        .font(.caption)
        .foregroundStyle(overLimit ? .red : .secondary)
        .monospacedDigit()
        .fixedSize()
        .accessibilityIdentifier(identifier)
    }

    private func validationMessage(_ issue: ListEditorValidationIssue) -> LocalizedStringKey {
      switch issue {
      case .nameStartsWithNumber:
        "Names can’t start with a number."
      case .nameTooLong(let overflow):
        "Name exceeds the limit by \(overflow) characters."
      case .descriptionTooLong(let overflow):
        "Description exceeds the limit by \(overflow) characters."
      }
    }

    private var hasCustomBanner: Bool {
      if case .custom = appearance?.states[list?.id ?? ""]?.value?.banner { true } else { false }
    }
    private func load() async {
      guard !loading else { return }
      if let list {
        if ready {
          // Banner and muting state load beside the editable fields, never ahead of them.
          if let appearance, appearance.available {
            await appearance.loadIfNeeded(list.id, owner: owner)
          }
          return
        }
        loading = true
        readProblem = nil
        defer { loading = false }
        // The summary lacked its owner or privacy: one read supplies both before editing.
        let fresh: ListSummary?
        if let appearance, appearance.available {
          fresh = await appearance.load(list.id, owner: owner)?.value.list
        } else {
          fresh = await manager.refreshOwned(list.id, owner: owner)
        }
        guard !Task.isCancelled else { return }
        guard let fresh else {
          readProblem = String(localized: "Could not read list settings from X.")
          return
        }
        guard fresh.ownerID == owner.id.userID else {
          readProblem = String(localized: "Only the list’s current owner can change it.")
          return
        }
        guard let privacy = fresh.isPrivate else {
          readProblem = String(
            localized:
              "X did not provide this list’s privacy setting. Read the latest list before editing.")
          return
        }
        details = ListDetails(
          name: fresh.name, description: fresh.description ?? "", isPrivate: privacy)
        original = details
        ready = true
      } else if let recovered = await manager.resumeCreation(owner: owner) {
        completed(recovered)
        dismiss()
      }
    }
    private var recoveryID: String? {
      guard let url = URL(string: recoveryLink.trimmingCharacters(in: .whitespacesAndNewlines)),
        url.scheme == "https", ["x.com", "www.x.com"].contains(url.host?.lowercased() ?? "")
      else { return nil }
      let parts = url.path.split(separator: "/")
      guard parts.count == 3, parts[0] == "i", parts[1] == "lists", !parts[2].isEmpty else {
        return nil
      }
      return String(parts[2])
    }
    private func save() async {
      guard ready, details.isValid, list == nil || details != original else { return }
      let result =
        if let list {
          await manager.update(list.id, details: details, owner: owner)
        } else {
          await manager.create(details, owner: owner)
        }
      if let result {
        completed(result)
        dismiss()
      }
    }
  }

  struct ListManagementNotice: View {
    let manager: ListManagementModel
    var body: some View {
      LocalRequestCooldownNotice(cooldown: manager.cooldown)
      if manager.busy { StatusRow(working: Text("Confirming with X…")) }
      if let error = manager.error {
        Section {
          switch error {
          case .uncertainCreation:
            StatusRow(
              tone: .unknown,
              Text(
                "The creation result is unknown. Check your lists before starting another creation; Roost won’t resend this attempt."
              ))
          case .notOwner:
            StatusRow(tone: .failure, Text("Only the list’s current owner can change it."))
          case .invalidFields:
            StatusRow(
              tone: .failure,
              Text(
                "Use a name up to 25 characters and a description up to 100 characters. Names can’t start with a number."
              ))
          case .corruptJournal:
            StatusRow(
              tone: .failure,
              Text(
                "The saved creation receipt is unavailable. Check your lists before creating another list."
              ))
          default:
            StatusRow(
              tone: .unknown,
              Text("X hasn’t confirmed the change. Read the latest list before trying again."))
          }
        }.accessibilityIdentifier("list-management-error")
      }
      if manager.cacheFailed {
        StatusRow(
          tone: .failure,
          Text("The server confirmed the change, but the local cache couldn’t be updated.")
        )
        .accessibilityIdentifier("list-management-cache-error")
      }
    }
  }
#endif
