#if canImport(UIKit)
  import CoreTransferable
  import Foundation
  import Observation
  import PhotosUI
  import RoostAppleBridges
  import RoostApplication
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import RoostPlatform
  import RoostText
  import SwiftUI
  import UIKit
  import UniformTypeIdentifiers

  struct FeedbackActionButtonStyle: ButtonStyle {
    @Environment(\.readingDisplay.accent) private var readingAccent
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
      configuration.label.frame(minWidth: 44, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
        .foregroundStyle(configuration.role == .destructive ? Color.red : readingAccent)
        .opacity(!enabled ? 0.45 : configuration.isPressed ? 0.65 : 1)
    }
  }

  struct ComposerFeedback<Content: View>: View {
    @State private var contentHeight: CGFloat = 44
    @ViewBuilder let content: Content
    var body: some View {
      ScrollView {
        VStack(alignment: .leading, spacing: 8) { content }
          .font(.footnote).buttonStyle(FeedbackActionButtonStyle())
          .padding(.horizontal, ReadingStyle.pageInset).padding(.vertical, 8)
          .frame(maxWidth: .infinity, alignment: .leading)
          .onGeometryChange(for: CGFloat.self) {
            $0.size.height
          } action: {
            contentHeight = $0
          }
      }
      .frame(height: min(contentHeight, 180)).background(.bar)
      .accessibilityElement(children: .contain).accessibilityIdentifier("composer-feedback")
    }
  }

  struct ComposerDestinationButton: View {
    let model: ComposerModel
    let choose: () -> Void
    var body: some View {
      if model.communitySource?.communityPublishingAvailable == true,
        !model.isThreadItem,
        model.target == .newPost || model.isCommunityDraft
      {
        // The chevron marks a choice of value, as on the other pickers.
        Button {
          choose()
        } label: {
          HStack(spacing: 6) {
            Label(
              String(
                localized:
                  "Post to: \(model.target.communityDestination?.name ?? String(localized: "Everyone"))"
              ),
              systemImage: "person.3"
            )
            Image(systemName: "chevron.up.chevron.down").font(.caption)
          }
          .minimumTapTarget()
        }
        .disabled(!model.canChangeDestination)
        .accessibilityIdentifier("composer-destination")
      }
    }
  }

  /// What the post answers or quotes. A reply's target sits above the text with a thread line
  /// running down to it, as replies read in a thread; a quoted post sits below the text as the
  /// card it will become, so the editor shows the post as it will be read.
  struct ComposerTargetSection: View {
    let model: ComposerModel
    var body: some View {
      if let target = targetDescription {
        Section {
          if isQuote {
            VStack(alignment: .leading, spacing: 4) {
              Label(target, systemImage: "quote.bubble")
                .font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
              if let text = model.context?.text, !text.isEmpty {
                Text(text).font(.subheadline).lineLimit(4)
              }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .readingCard()
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("composer-target")
          } else {
            HStack(alignment: .top, spacing: 10) {
              // The thread line joins the post being answered to the reply below it.
              Capsule().fill(.quaternary).frame(width: 2).padding(.leading, 9)
                .padding(.top, 2).accessibilityHidden(true)
              VStack(alignment: .leading, spacing: 6) {
                Label(target, systemImage: "bubble.left").font(.subheadline.weight(.semibold))
                if let text = model.context?.text, !text.isEmpty {
                  Text(text).font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                }
              }
              .padding(.bottom, 4)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("composer-target")
          }
        }
      }
    }
    private var isQuote: Bool {
      if case .quote = model.target { return true }
      return false
    }
    private var targetDescription: String? {
      let author = model.context?.author.map { "@" + $0 }
      switch model.target {
      case .reply:
        return author.map { String(localized: "Replying to \($0)") }
          ?? String(localized: "Replying to a post")
      case .quote:
        return author.map { String(localized: "Quoting \($0)") }
          ?? String(localized: "Quoting a post")
      case .community: return nil
      case .newPost: return nil
      }
    }
  }

  struct ComposerImportFeedback: View {
    let model: ComposerModel
    let cancel: () -> Void
    var body: some View {
      if model.importing {
        ProgressView("Adding…").accessibilityIdentifier("composer-importing")
        Button("Cancel adding") {
          cancel()
        }
        .accessibilityIdentifier("composer-cancel-import")
      }
      if model.mediaEditFailed && !model.editingMedia {
        Text(
          "This media could not be edited. The original and your previous selection are still available."
        )
        .font(.footnote).foregroundStyle(.secondary)
      }
      if let failure = model.importFailure {
        Group {
          switch failure {
          case .capacity:
            Text("Not enough attachment slots. Select fewer files; nothing was added.")
          case .unavailable:
            Text(
              "The selected items could not be added. Nothing was added; try selecting them again."
            )
          case .choiceImage:
            Text(
              "This image could not be added. Choose a single PNG, JPEG, HEIC or HEIF image; animated images aren't supported."
            )
          }
        }
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("composer-import-failed")
      }
    }
  }

  struct ComposerRenderedFramesKey: SwiftUI.PreferenceKey {
    static let defaultValue: [String: [CGRect]] = [:]
    static func reduce(value: inout [String: [CGRect]], nextValue: () -> [String: [CGRect]]) {
      for (key, rects) in nextValue() {
        value[key, default: []].append(contentsOf: rects)
      }
    }
  }

  extension View {
    fileprivate func reportComposerFrame(_ identifier: String) -> some View {
      background {
        GeometryReader { proxy in
          Color.clear.preference(
            key: ComposerRenderedFramesKey.self,
            value: [identifier: [proxy.frame(in: .global)]])
        }
      }
    }
  }

  struct ComposerSuggestionsList: View {
    private static let handleColor = Color(uiColor: .secondaryLabel)
    @Environment(\.dynamicTypeSize) private var dynamicType
    let candidates: [ComposerCandidate]
    let floating: Bool
    let select: (ComposerCandidate) -> Void

    var body: some View {
      Group {
        if floating {
          VStack(alignment: .leading, spacing: 4) {
            Text("Suggestions")
              .font(.caption)
              .foregroundStyle(.secondary)
              .padding(.horizontal, 12)
              .padding(.top, 8)
            ScrollView {
              LazyVStack(alignment: .leading, spacing: 0) {
                rows
              }
            }
          }
          .background(
            .regularMaterial,
            in: RoundedRectangle(cornerRadius: ReadingStyle.cardRadius, style: .continuous)
          )
          .overlay {
            RoundedRectangle(cornerRadius: ReadingStyle.cardRadius, style: .continuous)
              .stroke(.separator, lineWidth: 0.5)
              .allowsHitTesting(false)
          }
          .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
          .reportComposerFrame("composer-suggestions-popover")
          .accessibilityElement(children: .contain)
          .accessibilityIdentifier("composer-suggestions-popover")
        } else {
          VStack(alignment: .leading, spacing: 4) {
            Text("Suggestions").font(.caption).foregroundStyle(.secondary)
            rows
          }
          .reportComposerFrame("composer-suggestions-inline")
          .accessibilityElement(children: .contain)
          .accessibilityIdentifier("composer-suggestions-inline")
        }
      }
    }

    private var rows: some View {
      ForEach(candidates) { candidate in
        Button {
          select(candidate)
        } label: {
          Group {
            switch candidate {
            case .person(let person):
              if !floating && dynamicType.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                  Text(person.name)
                  Text("@\(person.username)").foregroundStyle(.secondary)
                }
              } else if floating {
                // One line each keeps a long name from squeezing the handle. The handle uses a
                // fixed system color: SwiftUI's secondary styles blend with the popover's
                // material, which they cannot reach from inside its scroll view, and drew nothing.
                VStack(alignment: .leading, spacing: 0) {
                  Text(person.name).lineLimit(1)
                  Text("@\(person.username)").font(.footnote).foregroundStyle(Self.handleColor)
                    .lineLimit(1)
                }
              } else {
                HStack(spacing: 6) {
                  Text(person.name)
                  Text("@\(person.username)").foregroundStyle(.secondary)
                }
              }
            case .topic(let topic):
              Text(topic).lineLimit(floating ? 1 : nil)
            }
          }
          .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
          .padding(.horizontal, floating ? 12 : 0)
          .padding(.vertical, !floating && dynamicType.isAccessibilitySize ? 4 : 0)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .reportComposerFrame("composer-suggestion-" + candidate.id)
        .accessibilityIdentifier("composer-suggestion-" + candidate.id)
      }
    }
  }

  struct ComposerTextSection: View {
    let model: ComposerModel
    let mentions: ComposerMentionsModel
    @Binding var selection: TextOffsets
    @Binding var isComposing: Bool
    @Binding var replacement: ComposerEditorReplacement?
    let placeholder: LocalizedStringKey
    let height: CGFloat
    let viewportSpace: Namespace.ID
    let showsInlineSuggestions: Bool
    let focusChanged: (Bool) -> Void
    let caretRectChanged: (CGRect?) -> Void
    let editorFrameChanged: (CGRect) -> Void
    let selectSuggestion: (ComposerCandidate) -> Void
    let importImages: ([NSItemProvider]) -> Void
    var body: some View {
      @Bindable var model = model
      Section {
        ComposerTextEditor(
          text: $model.text, selection: $selection, isComposing: $isComposing,
          replacement: replacement, focusChanged: focusChanged,
          caretRectChanged: caretRectChanged, maximumHeight: height,
          canImportImages: {
            model.canAddAttachment && !model.sendDelay.locksEditing
              && model.postState != .posting && !model.mediaIntentLocked
              && !model.checkingPublication
          },
          onImportImages: importImages
        )
        .overlay(alignment: .topLeading) {
          if model.text.isEmpty {
            Text(placeholder).foregroundStyle(.secondary).padding(.top, 8)
              .allowsHitTesting(false)
          }
        }
        .onGeometryChange(
          for: CGRect.self, of: { $0.frame(in: .named(viewportSpace)) }, action: editorFrameChanged
        )
        .accessibilityIdentifier("composer-text")
        .id("composer-body")
        if showsInlineSuggestions, !mentions.candidates.isEmpty {
          ComposerSuggestionsList(
            candidates: mentions.candidates, floating: false, select: selectSuggestion)
        }
      }
      .disabled(
        model.postState == .posting || model.mediaIntentLocked || model.checkingPublication)
    }
  }

  struct ComposerAttachmentRowView: View {
    @Environment(\.readingDisplay.accent) private var readingAccent
    @Environment(\.dynamicTypeSize) private var dynamicType
    @Environment(\.isEnabled) private var isEnabled
    let model: ComposerModel
    let attachment: DraftAttachment
    let tag: (UUID) -> Void
    @Binding var expanded: Bool
    let focusedALT: FocusState<UUID?>.Binding
    let edit: (UUID) -> Void
    var retryUpload: (() -> Void)? = nil
    var body: some View {
      let uploadState = model.attachmentUploadState(for: attachment)
      VStack(alignment: .leading, spacing: 4) {
        DisclosureGroup(isExpanded: $expanded) {
          expandedContents
        } label: {
          summary(uploadState)
        }
        .disclosureGroupStyle(.row)
        // The summary keeps its own colours; the controls inside take the accent for actions,
        // red for removing the attachment, and the secondary colour while the row is disabled.
        .tint(isEnabled ? readingAccent : .secondary)
        if case .failed(canRetry: true) = uploadState, let retryUpload {
          Button {
            retryUpload()
          } label: {
            Label("Retry upload", systemImage: "arrow.clockwise")
              .font(.callout)
              .minimumTapTarget(alignment: .leading)
          }
          .buttonStyle(.plain)
          .foregroundStyle(readingAccent)
          .reportComposerFrame("composer-attachment-retry-" + attachment.id.uuidString)
          .accessibilityIdentifier("composer-attachment-retry-" + attachment.id.uuidString)
        }
      }
      .reportComposerFrame("composer-attachment-details-" + attachment.id.uuidString)
      .accessibilityElement(children: .contain).accessibilityIdentifier(
        "composer-attachment-details-" + attachment.id.uuidString)
    }
    /// Where the composer scrolls to keep a focused description and its count in view.
    static func altAnchor(_ id: UUID) -> String { "composer-alt-field-" + id.uuidString }
    private var expandedContents: some View {
      VStack(alignment: .leading, spacing: 10) {
        moveControls
        tagControls
        editControls
        altControls
      }
    }
    private var moveControls: some View {
      HStack(spacing: 12) {
        Spacer()
        if model.attachments.count > 1 {
          Button {
            model.moveAttachment(attachment.id, by: -1)
          } label: {
            Label("Move attachment earlier", systemImage: "arrow.up").labelStyle(.iconOnly)
              .frame(minWidth: 45, minHeight: 45).contentShape(Rectangle())
          }
          .disabled(!model.canMoveAttachment(attachment.id, by: -1))
          .accessibilityIdentifier("composer-move-earlier-" + attachment.id.uuidString)
          Button {
            model.moveAttachment(attachment.id, by: 1)
          } label: {
            Label("Move attachment later", systemImage: "arrow.down").labelStyle(.iconOnly)
              .frame(minWidth: 45, minHeight: 45).contentShape(Rectangle())
          }
          .disabled(!model.canMoveAttachment(attachment.id, by: 1))
          .accessibilityIdentifier("composer-move-later-" + attachment.id.uuidString)
        }
        Button(role: .destructive) {
          model.removeAttachment(attachment.id)
        } label: {
          Label("Remove", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
            .frame(minWidth: 45, minHeight: 45).contentShape(Rectangle())
        }
        .foregroundStyle(
          isEnabled && !model.importing && !model.selectingAttachments ? .red : .secondary
        )
        .disabled(model.importing || model.selectingAttachments)
        .accessibilityIdentifier("composer-remove-attachment-" + attachment.id.uuidString)
      }.buttonStyle(.borderless)
    }
    @ViewBuilder private var tagControls: some View {
      if model.canTagPeople(attachment.id) {
        let tags = model.tags(for: attachment.id)
        VStack(alignment: .leading, spacing: 6) {
          Button {
            tag(attachment.id)
          } label: {
            Label("Tag people", systemImage: "person.crop.circle.badge.plus")
              .minimumTapTarget()
          }
          .accessibilityIdentifier("composer-tag-" + attachment.id.uuidString)
          ForEach(tags) { person in
            HStack {
              Text("Tagged @\(person.username)").font(.caption)
              Button(role: .destructive) {
                model.removeTag(person.user, from: attachment.id)
              } label: {
                Label("Remove", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                  .minimumTapTarget()
              }
              .accessibilityIdentifier("composer-tag-remove-" + person.user.userID)
            }
          }
        }
      }
    }

    @ViewBuilder private var editControls: some View {
      if [
        "image/png", "image/jpeg", "image/heic", "image/heif", "video/mp4", "video/quicktime",
      ].contains(attachment.contentType ?? "") {
        let layout =
          dynamicType.isAccessibilitySize
          ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
          : AnyLayout(HStackLayout(spacing: 12))
        layout {
          Button {
            edit(attachment.id)
          } label: {
            Label(
              attachment.contentType?.hasPrefix("video/") == true
                ? String(localized: "Trim video") : String(localized: "Crop photo"),
              systemImage: "crop"
            ).minimumTapTarget()
          }.disabled(!model.canEditAttachment(attachment.id))
            .accessibilityIdentifier("composer-edit-" + attachment.id.uuidString)
          if attachment.edit != nil {
            Button {
              Task { await model.restoreOriginalAttachment(attachment.id) }
            } label: {
              Text("Restore original").minimumTapTarget()
            }
            .disabled(!model.canEditAttachment(attachment.id))
            .accessibilityIdentifier("composer-undo-edit-" + attachment.id.uuidString)
          }
        }
        if attachment.edit != nil {
          Label("Edited media · Original kept", systemImage: "checkmark.circle")
            .font(.caption).foregroundStyle(.secondary)
            .accessibilityIdentifier("composer-edited-" + attachment.id.uuidString)
        }
      }
    }
    @ViewBuilder private var altControls: some View {
      if PhotoAltText.supports(attachment.contentType) {
        // A standing title and a field of its own, so the description reads as an input.
        VStack(alignment: .leading, spacing: 6) {
          Text("Description (ALT)").font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary).accessibilityHidden(true)
          TextField(
            "Photo description",
            text: Binding(
              get: {
                model.attachments.first { $0.id == attachment.id }?.altText ?? ""
              },
              set: { model.setAltText($0, for: attachment.id) }), axis: .vertical
          )
          .lineLimit(2...5).foregroundStyle(Color.primary)
          .padding(.horizontal, 10).padding(.vertical, 8)
          .background(
            Color.secondary.opacity(0.12),
            in: RoundedRectangle(cornerRadius: ReadingStyle.controlRadius, style: .continuous)
          )
          .focused(focusedALT, equals: attachment.id)
          .accessibilityIdentifier("composer-alt-\(attachment.id.uuidString)")
          let left = PhotoAltText.remaining(attachment.altText)
          if focusedALT.wrappedValue == attachment.id || left < 100 {
            Text("Description: \(left) characters left")
              .font(.caption).foregroundStyle(left < 0 ? Color.red : Color.secondary)
          }
        }
        .id(Self.altAnchor(attachment.id))
      }
      if Self.warningMediaTypes.contains(attachment.contentType ?? "") {
        Menu {
          ForEach(MediaSensitiveWarning.allCases) { warning in
            Button {
              var selected = attachment.sensitiveWarnings
              if let index = selected.firstIndex(of: warning) {
                selected.remove(at: index)
              } else {
                selected.append(warning)
              }
              model.setWarnings(selected, for: attachment.id)
            } label: {
              Label(
                warningTitle(warning),
                systemImage: attachment.sensitiveWarnings.contains(warning) ? "checkmark" : "")
            }
            .accessibilityIdentifier("composer-warning-" + warning.rawValue)
          }
        } label: {
          Label(
            attachment.sensitiveWarnings.isEmpty
              ? String(localized: "Content warning")
              : String(localized: "Content warning: \(attachment.sensitiveWarnings.count)"),
            systemImage: "exclamationmark.triangle"
          )
          .minimumTapTarget()
        }
        .disabled(model.postState == .posting || model.mediaIntentLocked)
        .accessibilityIdentifier("composer-warning-" + attachment.id.uuidString)
      }
    }

    private static let warningMediaTypes: Set<String> = [
      "image/png", "image/jpeg", "image/heic", "image/heif", "image/gif", "video/mp4",
      "video/quicktime",
    ]

    private func warningTitle(_ warning: MediaSensitiveWarning) -> LocalizedStringKey {
      switch warning {
      case .adultContent: "Nudity"
      case .graphicViolence: "Violence"
      case .other: "Sensitive"
      }
    }
    private func summary(_ uploadState: ComposerAttachmentUploadState) -> some View {
      HStack(spacing: 12) {
        thumbnail(attachment)
          .frame(width: 96, height: 96)
          .overlay {
            ComposerAttachmentThumbnailStatusOverlay(
              state: uploadState, attachmentID: attachment.id)
          }
          .clipShape(RoundedRectangle(cornerRadius: ReadingStyle.controlRadius))
        VStack(alignment: .leading, spacing: 4) {
          attachmentTitle(attachment).font(.callout)
          if let statusText = ComposerAttachmentThumbnailStatusOverlay.statusText(for: uploadState)
          {
            Text(verbatim: statusText)
              .font(.caption.monospacedDigit())
              .foregroundStyle(statusColor(for: uploadState))
              .accessibilityIdentifier(
                "composer-attachment-status-label-" + attachment.id.uuidString)
          }
          if attachment.altText?.isEmpty == false {
            Text("ALT added").font(.caption).foregroundStyle(.secondary)
          }
          if attachment.edit != nil {
            Text("Edited").font(.caption).foregroundStyle(.secondary)
          }
        }
      }
      .foregroundStyle(isEnabled ? Color.primary : .secondary)
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("composer-attachment-toggle-" + attachment.id.uuidString)
      .accessibilityAddTraits(
        expanded ? .isSelected : [])
    }
    private func statusColor(for uploadState: ComposerAttachmentUploadState) -> Color {
      switch uploadState {
      case .failed: .red
      case .uploaded: .green
      default: .secondary
      }
    }
    private func attachmentTitle(_ attachment: DraftAttachment) -> Text {
      if attachment.contentType == "image/gif" { return Text("GIF") }
      if attachment.contentType?.hasPrefix("video/") == true { return Text("Video") }
      if attachment.contentType?.hasPrefix("image/") == true { return Text("Photo") }
      return Text("Attachment")
    }

    @ViewBuilder private func thumbnail(_ attachment: DraftAttachment) -> some View {
      ComposerAttachmentThumbnail(attachment: attachment, file: model.url(for: attachment))
    }
  }

  /// Drafts saved for the account. Editors are presented above this retained list.

  struct ComposerOptionsSection: View {
    let model: ComposerModel
    let unsent: UnsentPostsModel?
    @State private var expanded = false

    var body: some View {
      Section {
        if model.isThreadChild {
          Text("Only the first part of a thread can carry a reply audience or content disclosure.")
            .font(.footnote).foregroundStyle(.secondary)
          if model.canResetThreadChildOptions {
            Button("Remove post options from this part", role: .destructive) {
              model.resetThreadChildOptions()
            }
            .accessibilityIdentifier("composer-remove-thread-options")
          }
          if !model.options.isDefault {
            Text("This part has post options that block publishing. Remove them to continue.")
              .font(.footnote).foregroundStyle(.orange)
              .accessibilityIdentifier("composer-thread-options-blocked")
          }
        } else {
          DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 4) { choices }.padding(.top, 4)
          } label: {
            // Only the label carries the identifier; on the group it would replace those of
            // the choices inside.
            // A disclosure row: the title in the primary colour, what is set in the secondary.
            VStack(alignment: .leading, spacing: 2) {
              Text("Post options")
              if let summary {
                Text(verbatim: summary).font(.footnote).foregroundStyle(Color.secondary)
              }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("composer-options")
          }
          .disclosureGroupStyle(.row)
        }
      }
    }

    @ViewBuilder private var choices: some View {
      switch model.replyAudienceAvailability {
      case .available:
        Menu {
          ForEach(model.replyAudienceChoices) { policy in
            Button {
              model.setReplyAudience(policy)
            } label: {
              Label(
                title(policy),
                systemImage: model.options.reply == policy ? "checkmark" : "")
            }
            .accessibilityIdentifier("composer-reply-" + policy.rawValue)
          }
        } label: {
          // A value picked among the toggles: titled like them, the value in the accent.
          MenuPickerLabel {
            Text("Who can reply")
          } value: {
            Text(title(model.options.reply))
          }
        }
        .disabled(!model.canChangeReplyAudience)
        .accessibilityIdentifier("composer-reply-audience")
      case .reply:
        Text("X doesn't let you choose who can reply to a reply.")
          .font(.footnote).foregroundStyle(.secondary)
          .accessibilityIdentifier("composer-reply-audience-unavailable")
      case .unsupported:
        EmptyView()
      }
      Toggle(
        "Made with AI",
        isOn: Binding(
          get: { model.options.madeWithAI }, set: { model.setMadeWithAI($0) })
      )
      .disabled(!model.canChangeDisclosures)
      .frame(minHeight: 44)
      .accessibilityIdentifier("composer-disclosure-ai")
      Toggle(
        "Paid partnership",
        isOn: Binding(
          get: { model.options.paidPartnership }, set: { model.setPaidPartnership($0) })
      )
      .disabled(!model.canChangeDisclosures)
      .frame(minHeight: 44)
      .accessibilityIdentifier("composer-disclosure-paid")
      if !model.options.isDefault, !model.creationOptionsSupported {
        Text("These options are not available for this post's attachments or destination.")
          .font(.footnote).foregroundStyle(.secondary)
          .accessibilityIdentifier("composer-options-unsupported")
      }
      if !model.canChangeDisclosures, model.creationOptionsSupported {
        Text("Options are locked while this draft is being saved or published.")
          .font(.footnote).foregroundStyle(.secondary)
      }
      if let unsent { UnsentScheduleToggle(composer: model, model: unsent) }
    }

    /// What differs from a plain post, so a folded row still shows it.
    private var summary: String? {
      var parts: [String] = []
      if model.replyAudienceAvailability == .available, model.options.reply != .everyone {
        parts.append(String(localized: title(model.options.reply)))
      }
      if model.options.madeWithAI { parts.append(String(localized: "Made with AI")) }
      if model.options.paidPartnership { parts.append(String(localized: "Paid partnership")) }
      if model.scheduleDate != nil { parts.append(String(localized: "Schedule")) }
      return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func title(_ policy: ReplyPermission) -> LocalizedStringResource {
      switch policy {
      case .everyone: "Everyone"
      case .following: "Accounts you follow"
      case .network: "Accounts you follow and who they follow"
      case .mentioned: "Only accounts you mention"
      case .verified: "Verified accounts"
      }
    }
  }
#endif
