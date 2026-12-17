import RoostDomain
import RoostIdentity
import SwiftUI

struct ReplyPermissionsView: View {
  let target: PostManagementTarget
  let model: ReplyPermissionsModel
  let disclosures: PostDisclosureModel
  let pins: ProfilePostPinModel
  let allowsReplyPermissions: Bool
  @Environment(\.dismiss) private var dismiss
  @State private var confirmed = false
  @State private var pinConfirmed = false
  @State private var aiOn = false
  @State private var paidOn = false
  @State private var disclosureConfirmed = false
  @State private var confirmingDiscard = false
  /// The sheet is named after its only section when the post offers no other, as its menu
  /// item is; that section then needs no header of its own.
  private var onlyDisclosures: Bool {
    disclosures.available && !pins.available && !(allowsReplyPermissions && model.available)
  }
  private var title: LocalizedStringKey {
    onlyDisclosures ? "Content disclosure" : "Post management"
  }
  /// Each section waits only for its own read or write; closing waits for all of them.
  private var replyBusy: Bool { model.pending.contains(target.post) }
  private var pinBusy: Bool { !pins.pending.isEmpty }
  private var disclosureBusy: Bool { disclosures.pending.contains(target.post) }
  /// Only a write under way holds the sheet open; a read can be left at any time.
  private var saving: Bool {
    model.saving.contains(target.post) || !pins.saving.isEmpty
      || disclosures.saving.contains(target.post)
  }

  var body: some View {
    NavigationStack {
      ReadingForm {
        if pins.available { pinSection }
        if replySectionShown { replySection }
        if disclosures.available { disclosureSection }
      }
      .navigationTitle(title)
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          ModalCloseButton {
            if disclosureEdited { confirmingDiscard = true } else { dismiss() }
          }.disabled(saving)
        }
      }
    }
    .presentationDetents([.medium, .large])
    .interactiveDismissDisabled(saving || disclosureEdited)
    .alert("Discard changes?", isPresented: $confirmingDiscard) {
      Button("Discard changes", role: .destructive) { dismiss() }
      Button("Keep editing", role: .cancel) {}
    } message: {
      Text("The content disclosure changes have not been sent to X.")
    }
    .task(id: target) {
      // The sections read together; the post detail they share is requested once.
      async let pin: Void = pins.refresh(target)
      async let reply: Void = allowsReplyPermissions ? model.refresh(target) : ()
      async let disclosure: Void = disclosures.available ? disclosures.refresh(target) : ()
      _ = await (pin, reply, disclosure)
      syncDisclosureToggles()
    }
    .accessibilityIdentifier("post-management-sheet")
  }

  /// Who can reply, with how reading and changing it went.
  private var replySectionShown: Bool {
    (allowsReplyPermissions && model.values[target.post]?.target == target) || replyBusy
      || model.failure(for: target.post) != nil || confirmed
      || model.cacheFailed.contains(target.post)
  }
  /// The reply permissions as read, when they can be shown for this post.
  private var replyValue: ReplyPermissionSnapshot? {
    guard allowsReplyPermissions, let value = model.values[target.post], value.target == target
    else { return nil }
    return value
  }
  private var replySection: some View {
    Section {
      if replyBusy { StatusRow(working: Text("Checking reply permissions…")) }
      if let value = replyValue {
        // The checkmark names the current choice; the sentence is only for a list that can't
        // be changed.
        if value.canChange, value.control != .unavailable {
          replyPicker(value.control)
        } else {
          current(value.control)
        }
      }
      if let failure = model.failure(for: target.post) {
        failureMessage(failure, reply: true)
        Button("Check reply permissions") {
          confirmed = false
          Task { await model.refresh(target) }
        }
        .disabled(replyBusy)
        .accessibilityIdentifier("reply-permissions-recheck")
      }
      if confirmed {
        StatusRow(tone: .success, Text("Reply permissions confirmed on X"))
          .accessibilityIdentifier("reply-permissions-confirmed")
      }
      if model.cacheFailed.contains(target.post) {
        StatusRow(
          tone: .failure,
          Text("Reply permissions were confirmed, but saved pages could not be updated."))
      }
    } header: {
      Text("Who can reply")
    } footer: {
      if let value = replyValue, !value.canChange || value.control == .unavailable {
        Text("Reply permissions cannot be changed for this post or account.")
      }
    }
  }

  private var disclosureSection: some View {
    Section {
      if disclosureBusy { StatusRow(working: Text("Checking content disclosures…")) }
      if let value = disclosures.values[target.post], value.target == target {
        Toggle("Made with AI", isOn: $aiOn)
          .disabled(
            disclosureBusy || disclosures.failure(for: target.post) == .unknown
              || !value.disclosure.canEditDeclarations
          )
          .accessibilityIdentifier("content-disclosure-ai")
        Toggle("Paid partnership", isOn: $paidOn)
          .disabled(
            disclosureBusy || disclosures.failure(for: target.post) == .unknown
              || !value.disclosure.canEditDeclarations
          )
          .accessibilityIdentifier("content-disclosure-paid")
        if aiOn != value.disclosure.aiGeneratedMedia
          || paidOn != value.disclosure.paidPromotion
        {
          // The switches are the choice; applying them needs no second confirmation.
          Button("Update content disclosure") {
            disclosureConfirmed = false
            let desired = ContentDisclosure(paidPromotion: paidOn, aiGeneratedMedia: aiOn)
            Task {
              disclosureConfirmed = await disclosures.change(desired, target: target)
              if !disclosureConfirmed { syncDisclosureToggles() }
            }
          }
          .disabled(
            disclosureBusy || disclosures.failure(for: target.post) == .unknown
              || !value.disclosure.canEditDeclarations
          )
          .accessibilityIdentifier("content-disclosure-apply")
        }
      }
      if disclosureConfirmed {
        StatusRow(tone: .success, Text("Content disclosure confirmed on X"))
          .accessibilityIdentifier("content-disclosure-confirmed")
      }
      if let failure = disclosures.failure(for: target.post) {
        failureMessage(failure, reply: false)
        Button("Check content disclosures") {
          disclosureConfirmed = false
          Task {
            await disclosures.refresh(target)
            syncDisclosureToggles()
          }
        }
        .disabled(disclosureBusy)
        .accessibilityIdentifier("content-disclosure-recheck")
      }
      if disclosures.cacheFailed.contains(target.post) {
        StatusRow(
          tone: .failure,
          Text("Content disclosure was confirmed, but saved pages could not be updated."))
      }
    } header: {
      if !onlyDisclosures { Text("Content disclosure") }
    } footer: {
      if let value = disclosures.values[target.post], value.target == target {
        VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
          Text(
            value.disclosure.isEmpty
              ? String(localized: "No content disclosure is set.")
              : String(localized: "This post carries a content label from X."))
          if !value.disclosure.canEditDeclarations {
            Text("This AI label cannot be changed in Roost.")
              .accessibilityIdentifier("content-disclosure-read-only")
          }
        }
      }
    }
  }

  /// The switches differ from X's labels and wait for "Update content disclosure".
  private var disclosureEdited: Bool {
    guard let value = disclosures.values[target.post], value.target == target else { return false }
    return aiOn != value.disclosure.aiGeneratedMedia || paidOn != value.disclosure.paidPromotion
  }
  private func syncDisclosureToggles() {
    guard let value = disclosures.values[target.post], value.target == target else { return }
    aiOn = value.disclosure.aiGeneratedMedia
    paidOn = value.disclosure.paidPromotion
  }

  private var pinSection: some View {
    Section("Pinned post on your profile") {
      if pinBusy { StatusRow(working: Text("Checking profile pin…")) }
      if let value = pins.values[target.post], value.target == target {
        let pinned = value.pin == .post(target.post)
        if pinned {
          Text("This post is pinned to your profile.")
        } else if case .post = value.pin {
          Text("Another post is pinned to your profile.")
        } else {
          Text("No post is pinned to your profile.")
        }
        // Pinning is reversible from the same row, so it applies at once.
        Button(
          pinned
            ? String(localized: "Unpin from your profile")
            : String(localized: "Pin to your profile")
        ) {
          pinConfirmed = false
          Task { pinConfirmed = await pins.change(!pinned, target: target) }
        }.disabled(pinBusy)
          .accessibilityIdentifier("profile-post-pin-change")
      }
      if pins.failed.contains(target.post) {
        StatusRow(
          tone: .unknown,
          Text("Couldn't confirm the profile pin. Check again before trying another change."))
      }
      if pins.values[target.post] == nil, pins.pending.isEmpty {
        Button("Check profile pin") {
          pinConfirmed = false
          Task { await pins.refresh(target) }
        }
        .disabled(pinBusy).accessibilityIdentifier("profile-post-pin-check")
      }
      if pinConfirmed {
        StatusRow(tone: .success, Text("Profile pin confirmed on X"))
          .accessibilityIdentifier("profile-post-pin-confirmed")
      }
      if pins.cacheFailed.contains(target.post) {
        StatusRow(
          tone: .failure,
          Text("The profile pin was confirmed, but saved pages could not be updated."))
      }
    }
  }

  /// Who can reply, as the system's inline choice list: the current choice carries the
  /// checkmark at full strength, and picking another applies it at once (it is changed back
  /// from the same list). The rows dim only while they cannot be used.
  private func replyPicker(_ control: ReplyControl) -> some View {
    Picker(
      "Who can reply",
      selection: Binding<ReplyPermission?>(
        get: { ReplyPermission.allCases.first { $0.control == control } },
        set: { next in
          guard let next, next.control != control else { return }
          confirmed = false
          Task { confirmed = await model.change(next, target: target) }
        })
    ) {
      ForEach(ReplyPermission.allCases) { policy in
        Text(title(policy)).tag(Optional(policy))
          .accessibilityIdentifier("reply-permission-" + policy.rawValue)
      }
    }
    .pickerStyle(.inline)
    .labelsHidden()
    .disabled(replyBusy || model.failure(for: target.post) == .unknown)
  }

  @ViewBuilder private func failureMessage(_ failure: PostManagementFailure, reply: Bool)
    -> some View
  {
    switch failure {
    case .refused(let code) where reply && code == 496:
      StatusRow(
        tone: .failure, Text("X refused this reply audience (code 496). Choose another audience.")
      )
      .accessibilityIdentifier("reply-permissions-refused")
    case .refused(let code):
      StatusRow(
        tone: .failure,
        Text(
          code.map { String(localized: "X refused this change (code \($0)).") }
            ?? String(localized: "X refused this change."))
      ).accessibilityIdentifier("reply-permissions-refused")
    case .unknown:
      StatusRow(
        tone: .unknown,
        Text("This change may have been submitted. Check the current state before trying again.")
      )
      .accessibilityIdentifier("reply-permissions-unknown")
    case .network:
      StatusRow(
        tone: .failure,
        Text("The request could not be sent. Check your connection and try again.")
      )
      .accessibilityIdentifier("reply-permissions-network")
    case .unavailable:
      StatusRow(tone: .failure, Text("This change is not available for this post."))
        .accessibilityIdentifier("reply-permissions-unavailable")
    }
  }

  private func title(_ policy: ReplyPermission) -> LocalizedStringKey {
    switch policy {
    case .everyone: "Everyone"
    case .following: "Accounts you follow"
    case .network: "Accounts you follow and who they follow"
    case .mentioned: "Only accounts you mention"
    case .verified: "Verified accounts"
    }
  }

  @ViewBuilder private func current(_ value: ReplyControl) -> some View {
    switch value {
    case .everyone: Text("Current reply permissions: Everyone")
    case .accountsYouFollow: Text("Current reply permissions: Accounts you follow")
    case .network: Text("Current reply permissions: Accounts you follow and who they follow")
    case .mentionedOnly: Text("Current reply permissions: Only accounts you mention")
    case .verified: Text("Current reply permissions: Verified accounts")
    case .unsupported, .unavailable: Text("Current reply permissions are not supported.")
    }
  }
}
