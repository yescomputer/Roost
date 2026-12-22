#if canImport(UIKit)
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import SwiftUI

  /// The post's attachments as one row of thumbnails under the text, as X and the system show
  /// them: each thumbnail in the media corner and hairline, its upload state and a video's length
  /// as passive badges, a glass × to remove it and an ALT control on photos (with a check once
  /// described). Tapping a thumbnail opens its details (crop or trim, description, tags, content
  /// warning and order); a last cell adds more. Adding and removing animate, and the editor taps
  /// for each.
  struct ComposerAttachmentStrip<AddMenu: View>: View {
    let model: ComposerModel
    let open: (ComposerAttachmentDetailRequest) -> Void
    var retryUpload: (() -> Void)? = nil
    @ViewBuilder let addMenu: AddMenu
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// A thumbnail's side.
    static var thumbnail: CGFloat { 96 }

    var body: some View {
      if !model.attachments.isEmpty {
        VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
          ScrollView(.horizontal) {
            HStack(spacing: ReadingStyle.columnSpacing) {
              ForEach(model.attachments) { attachment in
                ComposerAttachmentCell(model: model, attachment: attachment, open: open)
                  .transition(ReadingStyle.insertion(reduced: reduceMotion))
              }
              if model.canAddAttachment {
                ReadingMenu {
                  addMenu.labelStyle(.titleAndIcon)
                } label: {
                  Label("Add attachments", systemImage: "plus")
                    .labelStyle(.iconOnly).font(.title3.weight(.medium))
                    .frame(width: Self.thumbnail, height: Self.thumbnail)
                    .background(
                      ReadingStyle.placeholderFill,
                      in: RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius)
                    )
                    .hairline(cornerRadius: ReadingStyle.mediaRadius)
                    .contentShape(RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius))
                }
                .accessibilityIdentifier("composer-add-more")
                .transition(.opacity)
              }
            }
          }
          .scrollIndicators(.hidden)
          if retryUpload != nil, failedUpload { retryButton }
        }
        .animation(ReadingStyle.motion(reduced: reduceMotion), value: model.attachments.map(\.id))
        .animation(ReadingStyle.motion(reduced: reduceMotion), value: model.canAddAttachment)
        // The editor drives the strip's own arrival and departure, and taps for each change.
        .transition(.opacity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("composer-attachments")
      }
    }

    private var failedUpload: Bool {
      model.attachments.contains {
        model.displayAttachmentUploadState(for: $0) == .failed(canRetry: true)
      }
    }

    /// The red mark on a thumbnail says which attachment failed; this row says so in words, with
    /// the symbol. Trying again sends the whole post, not just the upload, and says so.
    private var retryButton: some View {
      StatusRow(
        tone: .failure, Text("An attachment couldn't be uploaded."),
        retry: RetryAction(title: "Retry and post", identifier: "composer-attachment-retry") {
          retryUpload?()
        })
    }
  }

  /// Which attachment's details to show, and whether to start in its description.
  struct ComposerAttachmentDetailRequest: Identifiable, Equatable {
    let id: UUID
    var describes = false
  }

  private struct ComposerAttachmentCell: View {
    let model: ComposerModel
    let attachment: DraftAttachment
    let open: (ComposerAttachmentDetailRequest) -> Void

    var body: some View {
      Button {
        open(ComposerAttachmentDetailRequest(id: attachment.id))
      } label: {
        ComposerAttachmentTile(
          attachment: attachment, owner: model.owner, store: model.store,
          state: model.displayAttachmentUploadState(for: attachment))
      }
      .buttonStyle(.plain)
      .accessibilityLabel(ComposerAttachmentDetail.title(attachment))
      .accessibilityHint(Text("Shows this attachment's details."))
      .accessibilityIdentifier("composer-attachment-" + attachment.id.uuidString)
      .overlay(alignment: .topTrailing) { removeButton }
      .overlay(alignment: .bottomLeading) {
        if PhotoAltText.supports(attachment.contentType) { altButton }
      }
    }

    private var removeButton: some View {
      Button {
        model.removeAttachment(attachment.id)
      } label: {
        Image(systemName: "xmark").mediaControlSymbol()
          .padding(MediaBadgeMetrics.inset)
          .frame(
            width: ReadingStyle.minimumTap, height: ReadingStyle.minimumTap,
            alignment: .topTrailing
          )
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .disabled(model.importing || model.selectingAttachments)
      .accessibilityLabel(Text("Remove"))
      .accessibilityIdentifier("composer-remove-attachment-" + attachment.id.uuidString)
    }

    private var altButton: some View {
      let described = attachment.altText?.isEmpty == false
      return Button {
        open(ComposerAttachmentDetailRequest(id: attachment.id, describes: true))
      } label: {
        HStack(spacing: ReadingStyle.lineGap) {
          if described { Image(systemName: "checkmark") }
          Text(verbatim: "ALT")
        }
        .mediaControlLabel()
        .padding(MediaBadgeMetrics.inset)
        .frame(minHeight: ReadingStyle.minimumTap, alignment: .bottomLeading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(Text("Description (ALT)"))
      .accessibilityValue(described ? Text("ALT added") : Text(verbatim: ""))
      .accessibilityIdentifier("composer-alt-badge-" + attachment.id.uuidString)
    }
  }

  /// One attachment's thumbnail as every editor shows it: 96 pt square in the media corner and
  /// hairline, with its upload state (when known) as a passive badge in the top corner.
  struct ComposerAttachmentTile: View {
    let attachment: DraftAttachment
    let owner: AccountRef
    let store: any AttachmentStoring
    var state: ComposerAttachmentUploadState? = nil

    var body: some View {
      let shape = RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius)
      ComposerAttachmentThumbnail(attachment: attachment, owner: owner, attachments: store)
        .frame(
          width: ComposerAttachmentStrip<EmptyView>.thumbnail,
          height: ComposerAttachmentStrip<EmptyView>.thumbnail
        )
        .overlay(alignment: .topLeading) {
          if let state {
            ComposerAttachmentThumbnailStatusOverlay(state: state, attachmentID: attachment.id)
          }
        }
        .clipShape(shape).hairline(in: shape).contentShape(shape)
    }
  }

  extension View {
    /// A round control laid over media, such as a thumbnail's ×: one symbol on the over-media
    /// glass, as tall as a badge.
    func mediaControlSymbol() -> some View {
      font(.caption.weight(.semibold))
        .padding(MediaBadgeMetrics.symbolPadding)
        .foregroundStyle(.white)
        .floatingGlass(in: Circle(), style: .overMedia)
    }
  }

  /// One attachment's details, opened from its thumbnail: crop or trim and restore, its
  /// description, a content warning, tagged people, its place in the order and removing it.
  /// Changes apply as they are made; Done closes.
  struct ComposerAttachmentDetail: View {
    @Environment(\.dismiss) private var dismiss
    let model: ComposerModel
    let request: ComposerAttachmentDetailRequest
    let tagModel: PhotoTagModel
    var images: (any ImageLoading)? = nil
    var environment = MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false)
    @FocusState private var describing: Bool
    @State private var tagging = false
    @State private var mediaEditRequest: ComposerMediaEditRequest?

    var body: some View {
      NavigationStack {
        Group {
          if let attachment {
            form(attachment)
          } else {
            Color.clear.onAppear { dismiss() }
          }
        }
        .navigationTitle(attachment.map { Self.title($0) } ?? Text("Attachment"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .confirmationAction) {
            ModalDoneButton { dismiss() }.accessibilityIdentifier("composer-attachment-done")
          }
        }
      }
      .disabled(
        model.postState == .posting || model.mediaIntentLocked || model.checkingPublication
          || model.sendDelay.locksEditing
      )
      .sheet(isPresented: $tagging) {
        ComposerTagPicker(
          composer: model, attachmentID: request.id, model: tagModel, images: images,
          environment: environment)
      }
      .sheet(item: $mediaEditRequest, onDismiss: { model.cancelMediaEdit() }) { edit in
        MediaEditorView(model: model, request: edit)
      }
      .task {
        guard request.describes else { return }
        // After the sheet has settled, so the keyboard rises with the field in view.
        try? await Task.sleep(for: .milliseconds(350))
        describing = true
      }
    }

    private var attachment: DraftAttachment? {
      model.attachments.first { $0.id == request.id }
    }

    private func form(_ attachment: DraftAttachment) -> some View {
      ReadingForm {
        preview(attachment)
        if PhotoAltText.supports(attachment.contentType) {
          Section {
            let count = PhotoAltText.maximumLength - PhotoAltText.remaining(attachment.altText)
            EditorField(
              title: "Description (ALT)", count: count, limit: PhotoAltText.maximumLength,
              focused: describing, countIdentifier: "composer-alt-count-" + attachment.id.uuidString
            ) {
              TextField(
                "Photo description",
                text: Binding(
                  get: { self.attachment?.altText ?? "" },
                  set: { model.setAltText($0, for: request.id) }), axis: .vertical
              )
              .lineLimit(2...6)
              .focused($describing)
              .accessibilityIdentifier("composer-alt-\(attachment.id.uuidString)")
            }
          }
        }
        // What can be done with the attachment is one group of rows alike: titles in the label
        // colour, symbols in one column.
        Section {
          Group {
            ComposerAttachmentEditRows(
              model: model, attachment: attachment,
              edit: { mediaEditRequest = model.beginMediaEdit(attachment.id) })
            ComposerAttachmentWarningRow(model: model, attachment: attachment)
            if model.canTagPeople(attachment.id) {
              ComposerAttachmentTagRows(model: model, attachmentID: attachment.id) {
                tagging = true
              }
            }
            if model.attachments.count > 1 { orderRows(attachment) }
          }
          .labelStyle(.iconColumn)
        } footer: {
          if attachment.edit != nil {
            Text("Edited media · Original kept")
              .accessibilityIdentifier("composer-edited-" + attachment.id.uuidString)
          }
        }
        Section {
          Button("Remove", role: .destructive) {
            model.removeAttachment(attachment.id)
            dismiss()
          }
          .disabled(model.importing || model.selectingAttachments)
          .accessibilityIdentifier("composer-detail-remove-" + attachment.id.uuidString)
        }
      }
    }

    private func preview(_ attachment: DraftAttachment) -> some View {
      let state = model.displayAttachmentUploadState(for: attachment)
      let shape = RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius)
      return Section {
        VStack(spacing: ReadingStyle.columnSpacing) {
          ComposerAttachmentThumbnail(
            attachment: attachment, owner: model.owner, attachments: model.store, whole: true
          )
          .clipShape(shape).hairline(in: shape)
          .frame(height: Self.previewHeight)
          if let status = ComposerAttachmentThumbnailStatusOverlay.statusText(for: state) {
            uploadStatus(state, Text(verbatim: status))
              .accessibilityIdentifier(
                "composer-attachment-status-label-" + attachment.id.uuidString)
          }
        }
        .frame(maxWidth: .infinity)
        .listRowBackground(Color.clear)
      }
    }

    @ViewBuilder private func uploadStatus(
      _ state: ComposerAttachmentUploadState, _ message: Text
    ) -> some View {
      switch state {
      case .uploaded: StatusRow(tone: .success, message).fixedSize()
      case .failed: StatusRow(tone: .failure, message).fixedSize()
      default: StatusRow(working: message).fixedSize()
      }
    }

    private func orderRows(_ attachment: DraftAttachment) -> some View {
      // Only the ways this attachment can go: the first has no "earlier", the last no "later".
      Group {
        if model.canMoveAttachment(attachment.id, by: -1) {
          Button {
            model.moveAttachment(attachment.id, by: -1)
          } label: {
            Label("Move attachment earlier", systemImage: "arrow.backward").foregroundStyle(
              Color.primary)
          }
          .accessibilityIdentifier("composer-move-earlier-" + attachment.id.uuidString)
        }
        if model.canMoveAttachment(attachment.id, by: 1) {
          Button {
            model.moveAttachment(attachment.id, by: 1)
          } label: {
            Label("Move attachment later", systemImage: "arrow.forward").foregroundStyle(
              Color.primary)
          }
          .accessibilityIdentifier("composer-move-later-" + attachment.id.uuidString)
        }
      }
    }

    /// The preview's height: room for the picture without pushing the fields below the fold. It
    /// shows the whole picture as it will be posted, so a crop and a description can be checked.
    private static var previewHeight: CGFloat { 180 }

    static func title(_ attachment: DraftAttachment) -> Text {
      if attachment.contentType == "image/gif" { return Text("GIF") }
      if attachment.contentType?.hasPrefix("video/") == true { return Text("Video") }
      if attachment.contentType?.hasPrefix("image/") == true { return Text("Photo") }
      return Text("Attachment")
    }
  }

  /// Crop a photo or trim a video, and go back to the original once edited; the note that the
  /// original is kept shows here only.
  private struct ComposerAttachmentEditRows: View {
    let model: ComposerModel
    let attachment: DraftAttachment
    let edit: () -> Void

    var body: some View {
      if Self.editableTypes.contains(attachment.contentType ?? "") {
        Group {
          Button(action: edit) {
            Label(
              attachment.contentType?.hasPrefix("video/") == true
                ? String(localized: "Trim video") : String(localized: "Crop photo"),
              systemImage: "crop"
            ).foregroundStyle(Color.primary)
          }
          .disabled(!model.canEditAttachment(attachment.id))
          .accessibilityIdentifier("composer-edit-" + attachment.id.uuidString)
          if attachment.edit != nil {
            Button {
              Task { await model.restoreOriginalAttachment(attachment.id) }
            } label: {
              Label("Restore original", systemImage: "arrow.uturn.backward").foregroundStyle(
                Color.primary)
            }
            .disabled(!model.canEditAttachment(attachment.id))
            .accessibilityIdentifier("composer-undo-edit-" + attachment.id.uuidString)
          }
        }
      }
    }

    private static let editableTypes: Set<String> = [
      "image/png", "image/jpeg", "image/heic", "image/heif", "video/mp4", "video/quicktime",
    ]
  }

  /// The content warnings X lets an attachment carry, as a menu of choices.
  private struct ComposerAttachmentWarningRow: View {
    let model: ComposerModel
    let attachment: DraftAttachment

    var body: some View {
      if Self.warningMediaTypes.contains(attachment.contentType ?? "") {
        Group {
          ReadingMenu {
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
                  title(warning),
                  systemImage: attachment.sensitiveWarnings.contains(warning) ? "checkmark" : "")
              }
              .accessibilityIdentifier("composer-warning-" + warning.rawValue)
            }
          } label: {
            MenuPickerLabel {
              Label("Content warning", systemImage: "exclamationmark.triangle")
            } value: {
              Text(summary)
            }
          }
          .disabled(model.postState == .posting || model.mediaIntentLocked)
          // The label brings its own 44 pt; the row adds no more, as high as those around it.
          .listRowInsets(.vertical, ReadingStyle.inlineGap)
          .accessibilityIdentifier("composer-warning-" + attachment.id.uuidString)
        }
      }
    }

    private var summary: String {
      let titles = MediaSensitiveWarning.allCases.filter {
        attachment.sensitiveWarnings.contains($0)
      }.map { String(localized: title($0)) }
      return titles.isEmpty ? String(localized: "None") : titles.formatted(.list(type: .and))
    }

    private func title(_ warning: MediaSensitiveWarning) -> LocalizedStringResource {
      switch warning {
      case .adultContent: "Nudity"
      case .graphicViolence: "Violence"
      case .other: "Sensitive"
      }
    }

    private static let warningMediaTypes: Set<String> = [
      "image/png", "image/jpeg", "image/heic", "image/heif", "image/gif", "video/mp4",
      "video/quicktime",
    ]
  }

  /// People tagged in a photo, each removable in place, and the way to tag more.
  private struct ComposerAttachmentTagRows: View {
    let model: ComposerModel
    let attachmentID: UUID
    let tag: () -> Void

    var body: some View {
      Group {
        Button(action: tag) {
          Label("Tag people", systemImage: "person.crop.circle.badge.plus").foregroundStyle(
            Color.primary)
        }
        .accessibilityIdentifier("composer-tag-" + attachmentID.uuidString)
        ForEach(model.tags(for: attachmentID)) { person in
          HStack {
            Text("Tagged @\(person.username)")
            Spacer(minLength: ReadingStyle.columnSpacing)
            Button(role: .destructive) {
              model.removeTag(person.user, from: attachmentID)
            } label: {
              Label("Remove", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                .foregroundStyle(.secondary)
                .minimumTapTarget()
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("composer-tag-remove-" + person.user.userID)
          }
        }
      }
    }
  }
#endif
