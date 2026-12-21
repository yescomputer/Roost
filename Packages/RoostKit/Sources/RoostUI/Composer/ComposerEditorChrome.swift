#if canImport(UIKit)
  import Foundation
  import RoostDomain
  import RoostIdentity
  import SwiftUI

  extension ComposerAccount {
    /// What VoiceOver calls an editor written as `account`: every editor writes beside the
    /// account's avatar with no name line, so the editor itself says who posts. Another owner's
    /// snapshot names no one.
    static func spokenLabel(_ account: ComposerAccount?, owner: AccountRef?) -> String? {
      guard let account, let owner, account.owner == owner else { return nil }
      if let username = account.username { return String(localized: "Posting as @\(username)") }
      return String(localized: "Posting as \(account.name)")
    }
  }

  extension ComposerRemainingCount {
    /// The count as it sits in an editor's bottom tools, beside its secondary actions.
    func inEditorTools() -> some View {
      fixedSize().accessibilityShowsLargeContentViewer()
    }
  }

  extension Text {
    /// A one-word text action in the tools, such as Drafts or Edit: one line at its full width,
    /// never wrapped inside the word or cut short, with at least a 44 pt target. The target is
    /// fixed too, so a crowded row cannot narrow it under its text.
    func composerToolLabel() -> some View {
      lineLimit(1).frame(minWidth: ReadingStyle.minimumTap, minHeight: ReadingStyle.minimumTap)
        .fixedSize().contentShape(Rectangle())
    }
  }

  /// An editor's bottom glass: its tools capsule or, while a post waits before sending, the
  /// countdown card. Both are one glass shape (`FloatingGlassMorph`): pressing Post grows the
  /// capsule into the card and the card shrinks back when the wait ends, with
  /// `ReadingStyle.motion` (a fade under Reduce Motion), so the editor above gives way smoothly
  /// instead of jumping.
  struct ComposerBottomGlass<Tools: View, Countdown: View>: View {
    let showsCountdown: Bool
    @ViewBuilder let tools: (FloatingGlassMorph) -> Tools
    @ViewBuilder let countdown: (FloatingGlassMorph) -> Countdown
    @Namespace private var glass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
      let morph = FloatingGlassMorph(id: "composer-bottom", namespace: glass)
      FloatingGlassGroup {
        if showsCountdown { countdown(morph) } else { tools(morph) }
      }
      .animation(ReadingStyle.motion(reduced: reduceMotion), value: showsCountdown)
    }
  }

  extension View {
    /// The floating capsule under an editor that holds its tools, the remaining count and its
    /// secondary actions, so the navigation bar keeps only close, a centred title and the primary
    /// action. A sibling of the scrolling content, it rides above the keyboard.
    ///
    /// The row keeps one line at every text size: its text stops growing at the first
    /// accessibility size, the count and text actions keep their full width on one line, and an
    /// editor whose tools would not fit folds its insert tools into one menu (the post editor does
    /// so at accessibility sizes and in compact height) rather than squeezing a label.
    ///
    /// The tools are one set of single-layer symbols in the label colour, and Drafts is label
    /// text: the accent stays with the bar's primary action (Post, Reply), and a tool that can't
    /// be used now takes the system's disabled look. The count keeps its own colours.
    func composerToolCapsule(identifier: String, morph: FloatingGlassMorph? = nil) -> some View {
      tint(.primary)
        .symbolRenderingMode(.monochrome)
        .padding(.horizontal, 12).padding(.vertical, 4)
        // The tools are chrome: they stop growing at the first accessibility size, and a
        // long press on one shows it in the large content viewer instead.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .floatingGlass(in: Capsule(), morph: morph)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .composerReadingWidth()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }

    /// The glass card that takes the tools' place while a post waits before sending: a fixed
    /// control under the editor like the capsule, with the capsule's margins, so the bottom stays
    /// floating glass instead of turning into a bar. Its text stops growing at the same size: at
    /// the largest sizes in landscape a full-size card would push its own Send now button and
    /// the editor's header off screen; its buttons show in the large content viewer instead. The
    /// card keeps its own height; the scrolling editor above it gives way. With the capsule's
    /// `morph`, the capsule's glass grows into the card and back (`ComposerBottomGlass`).
    func composerSendDelayBar(morph: FloatingGlassMorph? = nil) -> some View {
      padding(ReadingStyle.cardInset)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .floatingGlass(in: RoundedRectangle(cornerRadius: ReadingStyle.cardRadius), morph: morph)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .composerReadingWidth()
    }

    /// At most the reading width, centred beyond it, as the editor's text column is: on iPad
    /// the tools, the countdown and the feedback stay under the text instead of spanning the
    /// sheet.
    func composerReadingWidth() -> some View {
      frame(maxWidth: ReadingStyle.readingWidth).frame(maxWidth: .infinity)
    }
  }

  struct ThreadPartsFooter: View {
    let model: ThreadComposerModel
    let itemCount: Int
    let listSpace: Namespace.ID
    let geometryStore: ThreadComposerGeometryStore

    var body: some View {
      Group {
        if itemCount < 2 {
          Text("Add at least two parts to publish.")
        } else if let index = model.emptyPart {
          Text("Part \(index + 1) is empty. Write it or remove it to publish.")
            .reportComposerFrame("thread-empty-part")
            .accessibilityIdentifier("thread-empty-part")
            .id(ThreadComposerScrollPolicy.emptyPartFooterID)
            .onGeometryChange(for: ThreadComposerVerticalSpan.self) { proxy in
              let frame = proxy.frame(in: .named(listSpace))
              return ThreadComposerVerticalSpan(minY: frame.minY, maxY: frame.maxY)
            } action: { span in
              geometryStore.footerSpan = span
            }
            .onDisappear { geometryStore.footerSpan = nil }
        }
      }
      .font(.footnote).foregroundStyle(.secondary)
    }
  }

  struct ThreadPartRemainingCount: View {
    let model: ThreadComposerModel
    let itemID: UUID

    var body: some View {
      ComposerRemainingCount(
        remaining: model.displayRemaining(for: itemID),
        identifier: "thread-remaining-" + itemID.uuidString, owner: model.owner
      ).inEditorTools()
    }
  }

  struct ThreadPublishToolbarButton: View {
    let model: ThreadComposerModel
    let title: LocalizedStringKey
    let action: () -> Void

    var body: some View {
      Button(role: .confirm, action: action) {
        ComposerPrimaryActionLabel(title: title)
      }
      .disabled(!model.canPublish || model.sendDelay.locksEditing)
      .accessibilityIdentifier("thread-post")
    }
  }

  struct ThreadOptionsBlockedNotice: View {
    let model: ThreadComposerModel

    var body: some View {
      if let blocked = model.optionsBlockedPart {
        StatusRow(
          tone: .unknown,
          Text(
            "Part \(blocked.index + 1) has post options that only the first part can carry. Open that part and remove its post options before publishing."
          )
        )
        .accessibilityIdentifier("thread-options-blocked")
      }
    }
  }

  struct ThreadDismissLock: ViewModifier {
    let model: ThreadComposerModel

    func body(content: Content) -> some View {
      content.interactiveDismissDisabled(
        model.needsCloseConfirmation || model.busy || model.isRunning
          || model.sendDelay.locksEditing
      )
    }
  }
#endif
