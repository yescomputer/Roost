#if canImport(UIKit)
  import RoostDomain
  import RoostIdentity
  import SwiftUI

  extension View {
    /// A tool in an editor's bottom tools: every symbol at the body size, large scale and
    /// medium weight, across a 44 pt target, so the symbols and the GIF glyph read as one set.
    /// Tools stand `columnSpacing` apart.
    func composerTool() -> some View {
      font(.body.weight(.medium)).imageScale(.large).minimumTapTarget()
    }
  }

  /// SF Symbols has no GIF symbol (a grid reads as layout): "GIF" in a rounded outline, drawn to
  /// the size and stroke of a large-scale body symbol so it sits level with the other tools.
  struct ComposerGIFGlyph: View {
    @ScaledMetric(relativeTo: .body) private var height: CGFloat = 19

    var body: some View {
      Text(verbatim: "GIF")
        .font(.system(size: height * 0.52, weight: .heavy, design: .rounded))
        .fixedSize()
        .frame(width: height * 1.3, height: height)
        .overlay {
          RoundedRectangle(cornerRadius: height * 0.24, style: .continuous)
            .strokeBorder(lineWidth: max(1.5, height * 0.09))
        }
        .accessibilityHidden(true)
    }
  }

  /// The haptics an editor plays (`ReadingHaptic`): a light tap when a poll is added. Adding or
  /// removing an attachment taps in the attachment strip, continuing as a thread in its button,
  /// and the send countdown when it starts; a published post is shown, not felt, and a failure
  /// taps with its notice. Kept apart so the editor's body does not follow the poll.
  struct ComposerHaptics: ViewModifier {
    let model: ComposerModel

    func body(content: Content) -> some View {
      content.readingHaptic(.press, trigger: model.poll != nil) { _, added in added }
    }
  }

  /// A field's title in an editor's content, such as a poll choice, the poll's length or a GIF's
  /// description: the name step in the secondary colour, the same in every editor.
  struct ComposerFieldTitle: View {
    let title: Text
    init(_ title: Text) { self.title = title }
    var body: some View {
      title.font(ReadingStyle.name).foregroundStyle(.secondary)
    }
  }

  /// The prompt over an empty `ComposerTextEditor`, in the post text size and the secondary
  /// colour, on the editor's first line (the text view's own top inset). Every editor shows it
  /// the same way.
  struct ComposerEditorPlaceholder: View {
    let title: LocalizedStringResource
    @Environment(\.readingDisplay.typography) private var typography
    /// `UITextView`'s top text inset, where the first line starts.
    static let textInset: CGFloat = 8
    var body: some View {
      Text(title).font(typography.body).foregroundStyle(.secondary)
        .padding(.top, Self.textInset).allowsHitTesting(false).accessibilityHidden(true)
    }
  }

  extension ComposerTextEditor {
    /// The height at which an editor among others (a thread's part, an X draft) stops growing
    /// and scrolls inside itself: about `lines` lines of post text.
    static func maximumHeight(lines: Int = 12, bodySize: CGFloat) -> CGFloat {
      font(bodySize).lineHeight * CGFloat(lines) + ComposerEditorPlaceholder.textInset * 2
    }
  }

  /// The account's picture in an editor: the timeline's avatar size and hairline by default, or
  /// smaller where it only marks a place, such as "Add to thread…".
  struct ComposerAccountAvatar: View {
    let account: ComposerAccount?
    let owner: AccountRef
    var size = ReadingStyle.avatar
    var body: some View {
      Group {
        if let picture = account?.owner == owner ? account?.picture : nil {
          Image(decorative: picture, scale: 1).resizable().scaledToFill()
        } else {
          Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(.secondary)
        }
      }
      .frame(width: size, height: size).clipShape(Circle())
      .hairline(in: Circle())
      .accessibilityHidden(true)
    }
  }

  extension View {
    /// A text field in an editor's content: a posted poll choice's fill, inset and corner, so a
    /// choice reads as it will be posted, and the other fields (a GIF's description) match it.
    /// A tap on the fill around the text calls `focus`, so the whole field takes a tap.
    func composerField(focus: @escaping () -> Void) -> some View {
      padding(PollChoiceCard.padding)
        .background {
          PollChoiceCard.shape.fill(.quaternary.opacity(PollChoiceCard.fill))
            .contentShape(PollChoiceCard.shape)
            .onTapGesture(perform: focus)
            .accessibilityHidden(true)
        }
    }
    /// The same field where nothing else follows its focus.
    func composerField() -> some View { modifier(SelfFocusingComposerField()) }
  }

  private struct SelfFocusingComposerField: ViewModifier {
    @FocusState private var focused: Bool
    func body(content: Content) -> some View {
      content.focused($focused).composerField { focused = true }
    }
  }
#endif
