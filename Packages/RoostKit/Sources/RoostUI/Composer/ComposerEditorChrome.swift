#if canImport(UIKit)
  import Foundation
  import RoostDomain
  import RoostIdentity
  import SwiftUI

  /// A disabled multiline field can still accept UIKit focus without updating FocusState.
  /// Reject that focus only inside the thread part being reordered.
  struct ThreadPartFocusGuard: UIViewRepresentable {
    final class Marker: UIView {
      override func didMoveToWindow() {
        super.didMoveToWindow()
        let notifications = NotificationCenter.default
        notifications.removeObserver(
          self, name: UITextView.textDidBeginEditingNotification, object: nil)
        guard window != nil else { return }
        notifications.addObserver(
          self, selector: #selector(editingBegan(_:)),
          name: UITextView.textDidBeginEditingNotification, object: nil)
        row?.endEditing(true)
      }

      private var row: UICollectionViewCell? {
        var ancestor = superview
        while let current = ancestor {
          if let cell = current as? UICollectionViewCell { return cell }
          ancestor = current.superview
        }
        return nil
      }

      @objc private func editingBegan(_ notification: Notification) {
        guard let editor = notification.object as? UITextView, let row,
          editor.isDescendant(of: row)
        else { return }
        editor.resignFirstResponder()
      }
    }

    func makeUIView(context: Context) -> Marker {
      let marker = Marker()
      marker.isUserInteractionEnabled = false
      return marker
    }

    func updateUIView(_ uiView: Marker, context: Context) {}
  }

  /// Who is posting, as every editor shows it above the text: the post composer, the thread
  /// editor and the editor for X drafts and scheduled posts share this header, so moving between
  /// them reads as one editor.
  struct ComposerAccountHeader: View {
    @Environment(\.dynamicTypeSize) private var dynamicType
    /// The account visible in the shell; another owner's snapshot falls back to a neutral label.
    let account: ComposerAccount?
    let owner: AccountRef
    var body: some View {
      let identity = account?.owner == owner ? account : nil
      let layout =
        dynamicType.isAccessibilitySize
        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
        : AnyLayout(HStackLayout(spacing: 10))
      layout {
        Group {
          if let picture = identity?.picture {
            Image(decorative: picture, scale: 1).resizable().scaledToFill()
          } else {
            Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(.secondary)
          }
        }.frame(width: 40, height: 40).clipShape(Circle())
        VStack(alignment: .leading, spacing: 2) {
          Text(identity?.name ?? String(localized: "Your account")).font(ReadingStyle.name)
            .accessibilityIdentifier("composer-account-name")
            .lineLimit(dynamicType.isAccessibilitySize ? nil : 1)
          if let username = identity?.username {
            Text("@\(username)").font(ReadingStyle.metadata).foregroundStyle(.secondary)
              .accessibilityIdentifier("composer-account-username")
              .lineLimit(dynamicType.isAccessibilitySize ? nil : 1)
          }
        }
      }
    }
  }

  extension ComposerAccountHeader {
    /// The header as the first row of a grouped list or form: on the page background, not in a
    /// card, and on the same leading edge as the composer's header.
    func listRow() -> some View {
      frame(maxWidth: .infinity, alignment: .leading)
        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }
  }

  extension ComposerRemainingCount {
    /// The count as it sits in an editor's bottom tools, beside its secondary actions.
    func inEditorTools() -> some View {
      lineLimit(1).minimumScaleFactor(0.8).fixedSize(horizontal: false, vertical: true)
        .accessibilityShowsLargeContentViewer()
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

  extension View {
    /// The floating capsule under an editor that holds its tools, the remaining count and its
    /// secondary actions, so the navigation bar keeps only close, a centred title and the primary
    /// action. A sibling of the scrolling content, it rides above the keyboard.
    ///
    /// The row keeps one line at every text size: its text stops growing at the first
    /// accessibility size, the count and text actions keep their full width on one line, and an
    /// editor whose tools would not fit folds its insert tools into one menu (the post editor does
    /// so at accessibility sizes and in compact height) rather than squeezing a label.
    func composerToolCapsule(identifier: String) -> some View {
      padding(.horizontal, 12).padding(.vertical, 4)
        // The tools are chrome: they stop growing at the first accessibility size, and a
        // long press on one shows it in the large content viewer instead.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .floatingGlass(in: Capsule())
        .padding(.horizontal, 12).padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }

    /// The glass card that takes the tools' place while a post waits before sending: a fixed
    /// control under the editor like the capsule, with the capsule's margins, so the bottom stays
    /// floating glass instead of turning into a bar. Its text stops growing at the same size: at
    /// the largest sizes in landscape a full-size card would push its own Send now button and
    /// the editor's header off screen; its buttons show in the large content viewer instead. The
    /// card keeps its own height; the scrolling editor above it gives way.
    func composerSendDelayBar() -> some View {
      padding(ReadingStyle.cardInset)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .floatingGlass(in: RoundedRectangle(cornerRadius: ReadingStyle.cardRadius))
        .padding(.horizontal, 12).padding(.vertical, 6)
    }
  }

  struct ThreadPartsFooter: View {
    let model: ThreadComposerModel
    let itemCount: Int
    let listSpace: Namespace.ID
    let geometryStore: ThreadComposerGeometryStore

    var body: some View {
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
  }

  struct ThreadPartRemainingCount: View {
    let model: ThreadComposerModel
    let itemID: UUID

    var body: some View {
      ComposerRemainingCount(
        remaining: model.displayRemaining(for: itemID),
        identifier: "thread-remaining-" + itemID.uuidString)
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
