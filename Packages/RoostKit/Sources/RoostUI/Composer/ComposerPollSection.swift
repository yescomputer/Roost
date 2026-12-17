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

    /// Scroll anchor for a poll choice row so its title, field and (for image polls) photo
    /// controls scroll cleanly above the bottom tools.
    static func choiceScrollAnchor(_ id: UUID) -> String {
      "composer-poll-choice-row-" + id.uuidString
    }

    var body: some View {
      if let poll = model.poll {
        Section {
          ForEach(poll.choices.enumerated(), id: \.element.id) { index, choice in
            VStack(alignment: .leading, spacing: 6) {
              HStack {
                Text("Choice \(index + 1)").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if poll.choices.count > 2 {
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
                    Label("Remove Choice \(index + 1)", systemImage: "minus.circle")
                      .labelStyle(.iconOnly).frame(
                        minWidth: ReadingStyle.minimumTap, minHeight: ReadingStyle.minimumTap)
                  }
                  .buttonStyle(.borderless)
                  .disabled(!model.canRemovePollChoice)
                  .accessibilityIdentifier("composer-remove-poll-choice-\(index + 1)")
                }
              }
              TextField(
                "Choice \(index + 1)",
                text: Binding(
                  get: { model.poll?.choices.first { $0.id == choice.id }?.label ?? "" },
                  set: { model.setPollChoice($0, for: choice.id) }), axis: .vertical
              )
              .autocorrectionDisabled()
              // The same fill and corners as the choice in the posted poll.
              .padding(12).background(
                .quaternary.opacity(0.5),
                in: RoundedRectangle(cornerRadius: ReadingStyle.controlRadius)
              )
              .focused(focusedChoice, equals: choice.id)
              .reportComposerFrame("composer-poll-choice-\(index + 1)")
              .accessibilityIdentifier("composer-poll-choice-\(index + 1)")
              // A text size change while the editor is open leaves the native field at its old
              // height, clipping the text; a new field measures at the new size.
              .id(dynamicType)
              if poll.isImagePoll {
                if let image = choice.image, let url = model.url(for: image) {
                  Button {
                    previewImage(image.id, url, choice.label)
                  } label: {
                    ComposerChoicePhoto(url: url)
                      .frame(maxWidth: .infinity).frame(height: 160)
                  }
                  .buttonStyle(.plain)
                  .accessibilityIdentifier("composer-poll-image-preview-\(index + 1)")
                }
                Menu {
                  Button("Choose from Photos", systemImage: "photo") {
                    chooseImage(choice.id, .photos)
                  }
                  Button("Choose from Files", systemImage: "folder") {
                    chooseImage(choice.id, .files)
                  }
                } label: {
                  HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "photo.badge.plus")
                      .fixedSize()
                    Text(imageMenuTitle(hasImage: choice.image != nil))
                      .lineLimit(nil)
                      .fixedSize(horizontal: false, vertical: true)
                      .frame(maxWidth: .infinity, alignment: .leading)
                  }
                  .fixedSize(horizontal: false, vertical: true)
                  .frame(
                    maxWidth: .infinity, minHeight: ReadingStyle.minimumTap, alignment: .leading
                  )
                  .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("composer-poll-image-menu-\(index + 1)")
                if choice.image != nil {
                  Button(role: .destructive) {
                    model.removePollChoiceImage(choice.id)
                  } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                      Image(systemName: "xmark.circle")
                        .fixedSize()
                      Text("Remove choice photo")
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(
                      maxWidth: .infinity, minHeight: ReadingStyle.minimumTap, alignment: .leading
                    )
                    .contentShape(Rectangle())
                  }
                  .buttonStyle(.borderless)
                  .accessibilityIdentifier("composer-poll-image-remove-\(index + 1)")
                }
              }
            }
            .id(Self.choiceScrollAnchor(choice.id))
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
            model.removePoll()
          } label: {
            Label("Remove poll", systemImage: "xmark.circle").minimumTapTarget(alignment: .leading)
          }
          .accessibilityIdentifier("composer-remove-poll")
          if model.hasUnsupportedPoll, !poll.isImagePoll,
            poll.choices.allSatisfy({
              !$0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            })
          {
            Text("This poll can't be posted from Roost yet. You can keep it as a draft.")
              .font(.footnote).foregroundStyle(.secondary)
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

    private func imageMenuTitle(hasImage: Bool) -> LocalizedStringKey {
      if hasImage { return "Replace choice photo" }
      return "Add choice photo"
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
        Text("Add post text before publishing a poll.")
          .font(.footnote).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .reportComposerFrame("composer-poll-needs-text")
          .accessibilityIdentifier("composer-poll-needs-text")
      case .emptyChoice:
        Text("Fill in every choice before posting the poll.")
          .font(.footnote).foregroundStyle(.secondary)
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

  /// Card-choice preview, deliberately separate from ordinary post media and its gallery.
  struct ComposerChoicePhoto: View {
    let url: URL
    @State private var image: UIImage?
    @State private var loadedURL: URL?
    var body: some View {
      Group {
        if loadedURL == url, let image {
          Image(uiImage: image).resizable().scaledToFit()
        } else {
          Image(systemName: "photo").frame(maxWidth: .infinity, minHeight: 80)
            .background(.quaternary)
        }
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
  }
#endif
