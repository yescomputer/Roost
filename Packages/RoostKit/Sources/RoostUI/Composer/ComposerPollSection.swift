#if canImport(UIKit)
  import Foundation
  import ImageIO
  import RoostDomain
  import RoostMedia
  import SwiftUI
  import UIKit

  enum ComposerChoiceImageSource { case photos, files }

  struct ComposerPollSection: View {
    let model: ComposerModel
    let focusedChoice: FocusState<UUID?>.Binding
    let chooseImage: (UUID, ComposerChoiceImageSource) -> Void
    let previewImage: (UUID, URL, String) -> Void
    @State private var confirmingTextOnly = false
    @Environment(\.dynamicTypeSize) private var dynamicType
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Scroll anchor for a poll choice row so its title, field and (for image polls) photo
    /// controls scroll cleanly above the bottom tools.
    static func choiceScrollAnchor(_ id: UUID) -> String {
      "composer-poll-choice-row-" + id.uuidString
    }

    var body: some View {
      if let poll = model.poll {
        Section {
          ForEach(poll.choices.enumerated(), id: \.element.id) { index, choice in
            ComposerPollChoiceRow(
              model: model, poll: poll, index: index, choice: choice,
              focusedChoice: focusedChoice, chooseImage: chooseImage, previewImage: previewImage
            )
            .id(Self.choiceScrollAnchor(choice.id))
            .transition(ReadingStyle.insertion(reduced: reduceMotion))
          }
          Button {
            if let newID = model.addPollChoice() {
              focusedChoice.wrappedValue = newID
            }
          } label: {
            Label("Add choice", systemImage: "plus.circle").minimumTapTarget(alignment: .leading)
          }
          .disabled(!model.canAddPollChoice)
          .reportComposerFrame("composer-add-poll-choice")
          .accessibilityIdentifier("composer-add-poll-choice")
          if poll.isImagePoll {
            Button {
              if poll.choices.contains(where: { $0.image != nil }) {
                confirmingTextOnly = true
              } else {
                model.useTextOnlyPoll()
              }
            } label: {
              Label("Use text only", systemImage: "text.alignleft")
                .minimumTapTarget(alignment: .leading)
            }
            .accessibilityIdentifier("composer-poll-text-only")
          } else {
            Button {
              model.usePollImages()
            } label: {
              Label("Add choice images", systemImage: "photo.on.rectangle")
                .minimumTapTarget(alignment: .leading)
            }
            .accessibilityIdentifier("composer-poll-use-images")
          }
          ComposerPollDurationFields(model: model)
          Button(role: .destructive) {
            // The poll leaves and the post's other sections close up behind it.
            withAnimation(ReadingStyle.motion(reduced: reduceMotion)) { model.removePoll() }
          } label: {
            Label("Remove poll", systemImage: "xmark.circle.fill")
              .minimumTapTarget(alignment: .leading)
          }
          .accessibilityIdentifier("composer-remove-poll")
          if model.hasUnsupportedPoll, !poll.isImagePoll,
            poll.choices.allSatisfy({
              !$0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            })
          {
            StatusRow(
              tone: .unknown,
              Text("This poll can't be posted from Roost yet. You can keep it as a draft."))
          }
        } header: {
          // Outside a List the header and footer are plain views, so they take the editor's own
          // title and note styles. Keeping the blocking notice here puts it above the choices and
          // clear of the bottom tools when the keyboard is open.
          VStack(alignment: .leading, spacing: 4) {
            Text(pollSectionTitle).font(ReadingStyle.name)
            ComposerPollRequirementNotice(model: model, poll: poll)
          }
        } footer: {
          Group {
            if poll.isImagePoll {
              Text(
                "Add a static image to every choice before posting. PNG, JPEG, HEIC and HEIF are supported."
              )
            } else {
              Text(
                "Text polls have two to four choices and run for five minutes to seven days. Other photos and videos can't be included."
              )
            }
          }.font(.footnote).foregroundStyle(.secondary)
        }
        .disabled(!model.canEditPoll)
        // Choices settle into place as they are added or removed, and when photos come or go.
        .animation(ReadingStyle.motion(reduced: reduceMotion), value: poll.choices.map(\.id))
        .animation(ReadingStyle.motion(reduced: reduceMotion), value: poll.isImagePoll)
        .onChange(of: dynamicType) {
          // The rebuilt field takes the focus back, so typing continues where it was.
          guard let focused = focusedChoice.wrappedValue else { return }
          Task { @MainActor in focusedChoice.wrappedValue = focused }
        }
        .alert(
          "Remove all poll images?", isPresented: $confirmingTextOnly
        ) {
          Button("Use text only", role: .destructive) { model.useTextOnlyPoll() }
          Button("Cancel", role: .cancel) {}
        } message: {
          Text("The choice labels and poll length will be kept.")
        }

      }
    }

    private var pollSectionTitle: LocalizedStringKey {
      if model.poll?.isImagePoll == true { return "Poll images" }
      return "Poll"
    }
  }

  private struct ComposerPollRequirementNotice: View {
    let model: ComposerModel
    let poll: DraftPoll

    var body: some View {
      switch ComposerPollRequirement.primary(text: model.text, poll: poll) {
      case .needsText:
        StatusRow(tone: .unknown, Text("Add post text before publishing a poll."))
          .fixedSize(horizontal: false, vertical: true)
          .reportComposerFrame("composer-poll-needs-text")
          .accessibilityIdentifier("composer-poll-needs-text")
      case .emptyChoice:
        StatusRow(tone: .unknown, Text("Fill in every choice before posting the poll."))
          .fixedSize(horizontal: false, vertical: true)
          .reportComposerFrame("composer-poll-empty-choice")
          .accessibilityIdentifier("composer-poll-empty-choice")
      case nil:
        EmptyView()
      }
    }
  }

  /// Keeps the focused poll choice inside the viewport when the header requirement notice appears
  /// or clears above it. Reading `model.text` here avoids invalidating `ComposerView.body` on
  /// every keystroke, and is skipped unless a poll choice is focused.
  struct ComposerPollRequirementScroll: ViewModifier {
    let model: ComposerModel
    let focusedChoice: UUID?
    let proxy: ScrollViewProxy

    private var requirement: ComposerPollRequirement? {
      guard focusedChoice != nil, let poll = model.poll else { return nil }
      return ComposerPollRequirement.primary(text: model.text, poll: poll)
    }

    func body(content: Content) -> some View {
      content.onChange(of: requirement) { previous, current in
        guard previous != nil, current == nil, let focusedChoice else { return }
        proxy.scrollTo(ComposerPollSection.choiceScrollAnchor(focusedChoice))
      }
    }
  }

  /// One choice of the poll being written: its title, the field in a posted choice's fill and
  /// corner, and for a photo poll its picture at the posted poll's shape and height.
  private struct ComposerPollChoiceRow: View {
    let model: ComposerModel
    let poll: DraftPoll
    let index: Int
    let choice: DraftPoll.Choice
    let focusedChoice: FocusState<UUID?>.Binding
    let chooseImage: (UUID, ComposerChoiceImageSource) -> Void
    let previewImage: (UUID, URL, String) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicType

    var body: some View {
      VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
        HStack {
          ComposerFieldTitle(Text("Choice \(index + 1)"))
          Spacer()
          if poll.choices.count > 2 { removeButton }
        }
        TextField(
          "Choice \(index + 1)",
          text: Binding(
            get: { model.poll?.choices.first { $0.id == choice.id }?.label ?? "" },
            set: { model.setPollChoice($0, for: choice.id) }), axis: .vertical
        )
        .autocorrectionDisabled()
        // Without a lower bound the empty field measured itself as no line at all once its
        // choice had a photo.
        .lineLimit(1...6)
        .composerField { focusedChoice.wrappedValue = choice.id }
        .focused(focusedChoice, equals: choice.id)
        .reportComposerFrame("composer-poll-choice-\(index + 1)")
        .accessibilityIdentifier("composer-poll-choice-\(index + 1)")
        // A text size change while the editor is open leaves the native field at its old
        // height, clipping the text; a new field measures at the new size.
        .id(dynamicType)
        if poll.isImagePoll { photoControls }
      }
    }

    private var removeButton: some View {
      Button(role: .destructive) {
        let nextFocus = ComposerPollFocusPolicy.nextFocusedChoiceAfterRemoval(
          removingID: choice.id,
          focusedID: focusedChoice.wrappedValue,
          choiceIDs: poll.choices.map(\.id))
        if focusedChoice.wrappedValue == choice.id {
          focusedChoice.wrappedValue = nextFocus
        }
        model.removePollChoice(choice.id)
      } label: {
        Label("Remove Choice \(index + 1)", systemImage: "xmark.circle.fill")
          .labelStyle(.iconOnly).overhangingTarget(alignment: .trailing)
      }
      .buttonStyle(.borderless)
      .disabled(!model.canRemovePollChoice)
      .accessibilityIdentifier("composer-remove-poll-choice-\(index + 1)")
    }

    @ViewBuilder private var photoControls: some View {
      if let image = choice.image, let url = model.url(for: image) {
        Button {
          previewImage(image.id, url, choice.label)
        } label: {
          ComposerChoicePhoto(url: url, fitsChoice: true)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("composer-poll-image-preview-\(index + 1)")
      }
      ReadingMenu {
        Button("Choose from Photos", systemImage: "photo") {
          chooseImage(choice.id, .photos)
        }
        Button("Choose from Files", systemImage: "folder") {
          chooseImage(choice.id, .files)
        }
      } label: {
        Label(
          choice.image != nil ? "Replace choice photo" : "Add choice photo",
          systemImage: "photo.badge.plus"
        )
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap, alignment: .leading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.borderless)
      .accessibilityIdentifier("composer-poll-image-menu-\(index + 1)")
      if choice.image != nil {
        Button(role: .destructive) {
          model.removePollChoiceImage(choice.id)
        } label: {
          Label("Remove choice photo", systemImage: "xmark.circle.fill")
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("composer-poll-image-remove-\(index + 1)")
      }
    }
  }

  /// Card-choice preview, deliberately separate from ordinary post media and its gallery. In a
  /// choice it takes the posted choice's picture shape, hairline and height for its width and
  /// shape; the full preview fits the photo whole.
  struct ComposerChoicePhoto: View {
    let url: URL
    var fitsChoice = false
    @State private var image: UIImage?
    @State private var loadedURL: URL?
    @State private var width: CGFloat = 0
    var body: some View {
      Group {
        if loadedURL == url, let image {
          Image(uiImage: image).resizable().aspectRatio(contentMode: fitsChoice ? .fill : .fit)
        } else {
          Image(systemName: "photo").font(.system(ReadingStyle.placeholderSymbolStyle))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ReadingStyle.placeholderFill)
        }
      }
      .modifier(ChoicePhotoFrame(fits: fitsChoice, size: size))
      .onGeometryChange(for: CGFloat.self) {
        $0.size.width
      } action: {
        width = $0
      }
      .task(id: url) {
        image = nil
        loadedURL = nil
        // Decoded off the main actor, straight at preview size.
        guard let thumbnail = try? await MediaBackgroundWork.thumbnail(url, maximumDimension: 1024),
          !Task.isCancelled
        else { return }
        image = UIImage(cgImage: thumbnail)
        loadedURL = url
      }
    }

    private var size: CGSize {
      let aspect = image.map { $0.size.width / max(1, $0.size.height) } ?? 1
      return PollChoiceCard.imageSize(width: max(1, width), aspect: aspect)
    }
  }

  private struct ChoicePhotoFrame: ViewModifier {
    let fits: Bool
    let size: CGSize
    func body(content: Content) -> some View {
      if fits {
        content.frame(width: size.width, height: size.height)
          .clipShape(PollChoiceCard.imageShape).hairline(in: PollChoiceCard.imageShape)
          .contentShape(PollChoiceCard.imageShape)
          // As wide as the choice whatever the picture, so its own width is what is measured.
          .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
      } else {
        content.frame(minHeight: PollChoiceCard.imageMinimumHeight)
      }
    }
  }
#endif
