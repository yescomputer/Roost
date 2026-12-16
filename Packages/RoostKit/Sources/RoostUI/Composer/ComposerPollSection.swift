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
                      .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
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
                  .frame(maxWidth: .infinity, minHeight: 45, alignment: .leading)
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
                    .frame(maxWidth: .infinity, minHeight: 45, alignment: .leading)
                    .contentShape(Rectangle())
                  }
                  .buttonStyle(.borderless)
                  .accessibilityIdentifier("composer-poll-image-remove-\(index + 1)")
                }
              }
            }
            .padding(.vertical, 4)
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
          if model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Text("Add post text before publishing a poll.")
              .font(.footnote).foregroundStyle(.secondary)
              .accessibilityIdentifier("composer-poll-needs-text")
          }
          // An empty choice keeps Post disabled; say so rather than leave it unexplained.
          if !poll.isImagePoll,
            poll.choices.contains(where: {
              $0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            })
          {
            Text("Fill in every choice before posting the poll.")
              .font(.footnote).foregroundStyle(.secondary)
              .accessibilityIdentifier("composer-poll-empty-choice")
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
          // title and note styles.
          Text(pollSectionTitle).font(ReadingStyle.name)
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
