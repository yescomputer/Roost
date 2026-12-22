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

  /// An action in the editor's feedback, such as View my profile: the accent, red when it
  /// destroys, across at least 44 pt. The system's borderless button draws the pressed and
  /// disabled looks.
  struct FeedbackActionButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
      Button(role: configuration.role, action: configuration.trigger) {
        configuration.label
          .frame(
            minWidth: ReadingStyle.minimumTap, minHeight: ReadingStyle.minimumTap,
            alignment: .leading
          )
          .contentShape(Rectangle())
      }
      .buttonStyle(.borderless)
    }
  }

  /// An editor's status bar: no material of its own, its natural height from its first frame
  /// (`PageStatusBarStack`).
  struct ComposerFeedback<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
      PageStatusBarStack {
        VStack(alignment: .leading, spacing: 8) { content }
          .font(.footnote).buttonStyle(FeedbackActionButtonStyle())
          .frame(maxWidth: .infinity, alignment: .leading)
          .pageStatusBarLayout()
      }
      .accessibilityElement(children: .contain).accessibilityIdentifier("composer-feedback")
    }
  }

  /// Where a new post goes, as the first row of the post's options: a picker row (colour rule
  /// 3), the title in the primary colour, the destination in the accent with the up-and-down
  /// chevron.
  struct ComposerDestinationButton: View {
    let model: ComposerModel
    let choose: () -> Void
    var body: some View {
      if Self.shows(for: model) {
        Button {
          choose()
        } label: {
          MenuPickerLabel {
            Label("Post to", systemImage: "person.3").labelStyle(.readingInline)
          } value: {
            Text(model.target.communityDestination?.name ?? String(localized: "Everyone"))
          }
          .frame(minHeight: ReadingStyle.minimumTap)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!model.canChangeDestination)
        .accessibilityIdentifier("composer-destination")
      }
    }
    static func shows(for model: ComposerModel) -> Bool {
      model.communitySource?.communityPublishingAvailable == true && !model.isThreadItem
        && (model.target == .newPost || model.isCommunityDraft)
    }
  }

  struct ComposerImportFeedback: View {
    let model: ComposerModel
    let cancel: () -> Void
    var body: some View {
      if model.importing {
        StatusRow(working: Text("Adding…")).accessibilityIdentifier("composer-importing")
        Button("Cancel adding") {
          cancel()
        }
        .accessibilityIdentifier("composer-cancel-import")
      }
      if model.mediaEditFailed && !model.editingMedia {
        StatusRow(
          tone: .failure,
          Text(
            "This media could not be edited. The original and your previous selection are still available."
          ))
      }
      if let failure = model.importFailure {
        StatusRow(tone: .failure, message(failure))
          .accessibilityIdentifier("composer-import-failed")
      }
    }
    private func message(_ failure: ComposerModel.ImportFailure) -> Text {
      switch failure {
      case .capacity:
        Text("Not enough attachment slots. Select fewer files; nothing was added.")
      case .unavailable:
        Text(
          "The selected items could not be added. Nothing was added; try selecting them again.")
      case .choiceImage:
        Text(
          "This image could not be added. Choose a single PNG, JPEG, HEIC or HEIF image; animated images aren't supported."
        )
      }
    }
  }

  struct ComposerSuggestionsList: View {
    @Environment(\.dynamicTypeSize) private var dynamicType
    let candidates: [ComposerCandidate]
    let floating: Bool
    let select: (ComposerCandidate) -> Void

    var body: some View {
      Group {
        if floating {
          // Paddings match ComposerSuggestionLayout's container padding and header height.
          VStack(alignment: .leading, spacing: ReadingStyle.inlineGap) {
            Text("Suggestions")
              .font(.caption)
              .foregroundStyle(.secondary)
              .accessibilityAddTraits(.isHeader)
              .padding(.horizontal, ReadingStyle.cardInset)
              .padding(.top, ComposerSuggestionLayout.containerPadding)
            ScrollView {
              LazyVStack(alignment: .leading, spacing: 0) {
                rows
              }
            }
          }
          // It floats over the editor, so it is glass, with the glass's own edge and shadow.
          .floatingGlass(
            in: RoundedRectangle(cornerRadius: ReadingStyle.cardRadius, style: .continuous)
          )
          .reportComposerFrame("composer-suggestions-popover")
          .accessibilityElement(children: .contain)
          .accessibilityIdentifier("composer-suggestions-popover")
        } else {
          VStack(alignment: .leading, spacing: ReadingStyle.inlineGap) {
            Text("Suggestions").font(.caption).foregroundStyle(.secondary)
              .accessibilityAddTraits(.isHeader)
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
                VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
                  Text(person.name)
                  Text("@\(person.username)").foregroundStyle(.secondary)
                }
              } else if floating {
                // One line each keeps a long name from squeezing the handle.
                VStack(alignment: .leading, spacing: 0) {
                  Text(person.name).lineLimit(1)
                  Text("@\(person.username)").font(.footnote).foregroundStyle(.secondary)
                    .lineLimit(1)
                }
              } else {
                HStack(spacing: ReadingStyle.componentSpacing) {
                  Text(person.name)
                  Text("@\(person.username)").foregroundStyle(.secondary)
                }
              }
            case .topic(let topic):
              Text(topic).lineLimit(floating ? 1 : nil)
            }
          }
          .frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap, alignment: .leading)
          .padding(.horizontal, floating ? ReadingStyle.cardInset : 0)
          .padding(
            .vertical, !floating && dynamicType.isAccessibilitySize ? ReadingStyle.inlineGap : 0
          )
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
    let placeholder: LocalizedStringResource
    let spokenLabel: String?
    let height: CGFloat
    let viewportSpace: Namespace.ID
    let showsInlineSuggestions: Bool
    let tracksCaret: Bool
    let caretTrackingToken: UInt64
    let focusesAfterPresentation: Bool
    let focusChanged: (Bool) -> Void
    let caretRectChanged: (CGRect?) -> Void
    let editorFrameChanged: (CGRect) -> Void
    let selectSuggestion: (ComposerCandidate) -> Void
    let importImages: ([NSItemProvider]) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var showsSuggestions: Bool { showsInlineSuggestions && !mentions.candidates.isEmpty }
    var body: some View {
      @Bindable var model = model
      Section {
        ComposerTextEditor(
          text: $model.text, selection: $selection, isComposing: $isComposing,
          replacement: replacement, focusChanged: focusChanged,
          focusesAfterPresentation: focusesAfterPresentation,
          tracksCaret: tracksCaret, caretTrackingToken: caretTrackingToken,
          caretRectChanged: caretRectChanged, maximumHeight: height,
          canImportImages: {
            model.canAddAttachment && !model.sendDelay.locksEditing
              && model.postState != .posting && !model.mediaIntentLocked
              && !model.checkingPublication
          },
          onImportImages: importImages,
          spokenLabel: spokenLabel
        )
        .overlay(alignment: .topLeading) {
          if model.text.isEmpty { ComposerEditorPlaceholder(title: placeholder) }
        }
        .onGeometryChange(
          for: CGRect.self, of: { $0.frame(in: .named(viewportSpace)) }, action: editorFrameChanged
        )
        .accessibilityIdentifier("composer-text")
        .id("composer-body")
        if showsSuggestions {
          ComposerSuggestionsList(
            candidates: mentions.candidates, floating: false, select: selectSuggestion
          )
          .transition(ReadingStyle.insertion(reduced: reduceMotion, anchor: .top))
        }
      }
      .disabled(
        model.postState == .posting || model.mediaIntentLocked || model.checkingPublication
      )
      // Suggestions open under the text and what follows makes room as they do; the list
      // changing while it shows is not animated.
      .animation(ReadingStyle.motion(reduced: reduceMotion), value: showsSuggestions)
    }
  }

  /// The post's options folded under one row: where it goes, who can reply, its disclosures and
  /// its schedule. Folded, the row ends with what differs from a plain post in the secondary
  /// colour, so a post bound for a community says so without opening the options.
  struct ComposerOptionsSection: View {
    let model: ComposerModel
    let unsent: UnsentPostsModel?
    var chooseDestination: () -> Void = {}
    @State private var expanded = false
    @Environment(\.dynamicTypeSize) private var dynamicType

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
            StatusRow(
              tone: .unknown,
              Text("This part has post options that block publishing. Remove them to continue.")
            )
            .accessibilityIdentifier("composer-thread-options-blocked")
          }
        } else {
          DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 4) {
              ComposerDestinationButton(model: model, choose: chooseDestination)
              choices
            }.padding(.top, 4)
          } label: {
            // Only the label carries the identifier; on the group it would replace those of
            // the choices inside.
            // A disclosure row: the title in the primary colour, what is set in the secondary
            // at the row's end, or under the title at accessibility sizes so none of it is cut.
            let layout =
              dynamicType.isAccessibilitySize
              ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
              : AnyLayout(
                HStackLayout(alignment: .firstTextBaseline, spacing: ReadingStyle.columnSpacing))
            layout {
              Text("Post options").layoutPriority(1)
              if let summary = Self.summary(for: model) {
                if !dynamicType.isAccessibilitySize { Spacer(minLength: 0) }
                Text(verbatim: summary).font(.footnote).foregroundStyle(Color.secondary)
                  .lineLimit(dynamicType.isAccessibilitySize ? nil : 1)
                  .truncationMode(.tail)
              }
            }
            .frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap, alignment: .leading)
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
        ReadingMenu {
          ForEach(model.replyAudienceChoices) { policy in
            Button {
              model.setReplyAudience(policy)
            } label: {
              Label(
                Self.title(policy),
                systemImage: model.options.reply == policy ? "checkmark" : "")
            }
            .accessibilityIdentifier("composer-reply-" + policy.rawValue)
          }
        } label: {
          // A value picked among the toggles: titled like them, the value in the accent.
          MenuPickerLabel {
            Text("Who can reply")
          } value: {
            Text(Self.title(model.options.reply))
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
      .frame(minHeight: ReadingStyle.minimumTap)
      .accessibilityIdentifier("composer-disclosure-ai")
      Toggle(
        "Paid partnership",
        isOn: Binding(
          get: { model.options.paidPartnership }, set: { model.setPaidPartnership($0) })
      )
      .disabled(!model.canChangeDisclosures)
      .frame(minHeight: ReadingStyle.minimumTap)
      .accessibilityIdentifier("composer-disclosure-paid")
      if !model.options.isDefault, !model.creationOptionsSupported {
        StatusRow(
          tone: .unknown,
          Text("These options are not available for this post's attachments or destination.")
        )
        .accessibilityIdentifier("composer-options-unsupported")
      }
      if !model.canChangeDisclosures, model.creationOptionsSupported {
        Text("Options are locked while this draft is being saved or published.")
          .font(.footnote).foregroundStyle(.secondary)
      }
      if let unsent { UnsentScheduleToggle(composer: model, model: unsent) }
    }

    /// What differs from a plain post, so a folded row still shows it: the community it goes
    /// to first, then who can reply, the disclosures and the schedule.
    static func summary(for model: ComposerModel) -> String? {
      var parts: [String] = []
      if let community = model.target.communityDestination?.name, !community.isEmpty {
        parts.append(community)
      }
      if model.replyAudienceAvailability == .available, model.options.reply != .everyone {
        parts.append(String(localized: title(model.options.reply)))
      }
      if model.options.madeWithAI { parts.append(String(localized: "Made with AI")) }
      if model.options.paidPartnership { parts.append(String(localized: "Paid partnership")) }
      if model.scheduleDate != nil { parts.append(String(localized: "Scheduled")) }
      return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func title(_ policy: ReplyPermission) -> LocalizedStringResource {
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
