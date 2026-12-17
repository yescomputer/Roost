#if canImport(UIKit)
  import Foundation
  import RoostApplication
  import RoostDomain
  import RoostIdentity
  import RoostPlatform
  import RoostText
  import SwiftUI
  import UIKit

  /// Renders a single thread part so typing in one part observes only that part's keyed text and
  /// remaining count rather than invalidating sibling parts or the enclosing list.
  struct ThreadComposerPartRow<RecoveryStatus: View>: View {
    let model: ThreadComposerModel
    let item: Draft
    let index: Int
    let confirmed: ThreadPostConfirmation?
    let partStatus: LocalizedStringKey?
    let canEdit: Bool
    let isEditingParts: Bool
    let keepFieldEnabled: Bool
    let closeDisabled: Bool
    let showsRecoveryStatus: Bool
    let focusedPart: FocusState<UUID?>.Binding
    let listSpace: Namespace.ID
    let geometryStore: ThreadComposerGeometryStore
    let onFocusedEditorHeightChanged: (UUID) -> Void
    let onOpenPostedPart: (URL) -> Void
    let onEditDetails: () -> Void
    @ViewBuilder let recoveryStatus: () -> RecoveryStatus

    var body: some View {
      @Bindable var bindableModel = model
      VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
        VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
          HStack {
            // Labelled like the post editor's own field titles, so the text stays the focus.
            Text("Part \(index + 1)").font(ReadingStyle.name).foregroundStyle(.secondary)
            Spacer()
            if confirmed != nil {
              Label("Posted", systemImage: "checkmark.circle")
            } else if let partStatus {
              Text(partStatus).foregroundStyle(.secondary)
            }
          }.font(ReadingStyle.metadata)
          if confirmed != nil {
            Text(item.text).readingLineSpacing(item.text, size: 17).textSelection(.enabled)
          } else {
            TextField(
              "What would you like to share?",
              text: $bindableModel[partText: item.id],
              // The post editor's placeholder colour, not the field's fainter default.
              prompt: Text("What would you like to share?").foregroundStyle(Color.secondary),
              axis: .vertical
            )
            .font(.body)
            .lineLimit(3...12).disabled((!canEdit && !keepFieldEnabled) || isEditingParts)
            .allowsHitTesting(!isEditingParts)
            .background { if isEditingParts { ThreadPartFocusGuard() } }
            .focused(focusedPart, equals: item.id)
            .reportComposerFrame("thread-text-" + item.id.uuidString)
            .accessibilityIdentifier("thread-text-" + item.id.uuidString)
            HStack {
              Spacer()
              ThreadPartRemainingCount(model: model, itemID: item.id)
                .reportComposerFrame("thread-remaining-" + item.id.uuidString)
            }
          }
        }
        .onGeometryChange(for: ThreadComposerVerticalSpan.self) { proxy in
          let frame = proxy.frame(in: .named(listSpace))
          return ThreadComposerVerticalSpan(minY: frame.minY, maxY: frame.maxY)
        } action: { previous, current in
          geometryStore.editorSpans[item.id] = current
          if focusedPart.wrappedValue == item.id, abs(current.height - previous.height) > 0.5 {
            onFocusedEditorHeightChanged(item.id)
          }
        }
        if showsRecoveryStatus { recoveryStatus() }
        if !item.attachments.isEmpty {
          ScrollView(.horizontal) {
            HStack {
              ForEach(item.attachments) { attachment in
                ComposerAttachmentThumbnail(
                  attachment: attachment, owner: model.owner, attachments: model.attachments
                )
                .frame(width: 96, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius))
                .accessibilityIdentifier("thread-attachment-" + attachment.id.uuidString)
              }
            }
          }.scrollIndicators(.hidden)
        }
        if let confirmation = confirmed {
          if let url = CanonicalLink.post(confirmation.post, username: nil) {
            Button {
              onOpenPostedPart(url)
            } label: {
              Text("Open posted part").minimumTapTarget()
            }.disabled(closeDisabled).buttonStyle(.borderless)
              .accessibilityIdentifier("thread-open-part-" + item.id.uuidString)
          }
        } else {
          Button(action: onEditDetails) {
            Text("Attachments and details").minimumTapTarget()
          }.disabled(!canEdit).buttonStyle(.borderless)
            .accessibilityIdentifier("thread-edit-part-" + item.id.uuidString)
        }
      }
      .padding(.vertical, ReadingStyle.componentSpacing)
      .onGeometryChange(for: ThreadComposerVerticalSpan.self) { proxy in
        let frame = proxy.frame(in: .named(listSpace))
        return ThreadComposerVerticalSpan(minY: frame.minY, maxY: frame.maxY)
      } action: { span in
        geometryStore.rowSpans[item.id] = span
      }
      .onDisappear { geometryStore.clear(item.id) }
      .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("thread-part-" + item.id.uuidString)
    }
  }
#endif
