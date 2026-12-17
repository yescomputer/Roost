import SwiftUI

/// A search field that sits in a page's content, drawn like the Search tab's system search bar:
/// a capsule in the tertiary fill, the magnifying glass leading, a secondary placeholder and a
/// clear button while there is text. The tertiary fill reads on a plain page and on a grouped
/// one, in both appearances, so no page picks its own colour. A page's own search, in its
/// navigation bar, stays the system's `.searchable`.
///
/// The field scrolls with the content, so it takes no glass.
struct CapsuleSearchField: View {
  private let prompt: Text
  @Binding private var text: String
  private let focus: FocusState<Bool>.Binding
  private let fieldIdentifier: String
  private let clearIdentifier: String
  private let submit: () -> Void
  private let clear: () -> Void

  /// `clear` runs in place of emptying the text, for a field whose clearing does more.
  init(
    _ prompt: Text, text: Binding<String>, focus: FocusState<Bool>.Binding,
    fieldIdentifier: String, clearIdentifier: String,
    submit: @escaping () -> Void, clear: (() -> Void)? = nil
  ) {
    self.prompt = prompt
    _text = text
    self.focus = focus
    self.fieldIdentifier = fieldIdentifier
    self.clearIdentifier = clearIdentifier
    self.submit = submit
    self.clear = clear ?? { text.wrappedValue = "" }
  }

  var body: some View {
    HStack(spacing: ReadingStyle.columnSpacing) {
      // The system bar's glass reads secondary, as the placeholder beside it does.
      Image(systemName: "magnifyingglass").foregroundStyle(Color.secondary)
        .accessibilityHidden(true)
      // A concrete colour: with the hierarchical `.secondary` the placeholder draws far paler
      // than the system search bar's.
      TextField(text: $text, prompt: prompt.foregroundStyle(Color.secondary)) { prompt }
        .foregroundStyle(.primary)
        .focused(focus)
        .submitLabel(.search)
        .onSubmit(submit)
        .autocorrectionDisabled()
        #if os(iOS)
          .textInputAutocapitalization(.never)
        #endif
        .accessibilityAddTraits(.isSearchField)
        .accessibilityIdentifier(fieldIdentifier)
      // The button keeps its place while hidden, so typing the first letter does not move the
      // text; while there is nothing to clear it is neither shown, tappable nor read.
      Button(action: clear) {
        Label("Clear search", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
          .foregroundStyle(.secondary).minimumTapTarget()
      }
      .buttonStyle(.plain)
      .opacity(text.isEmpty ? 0 : 1)
      .disabled(text.isEmpty)
      .accessibilityHidden(text.isEmpty)
      .accessibilityIdentifier(clearIdentifier)
    }
    .font(.body)
    .padding(.leading, ReadingStyle.cardInset)
    // At large text sizes the text grows past 44 pt and keeps a margin inside the capsule.
    .padding(.vertical, 4)
    .frame(minHeight: ReadingStyle.minimumTap)
    .background(.fill.tertiary, in: Capsule())
    // A tap anywhere in the capsule, as on the system bar, starts typing.
    .contentShape(Capsule())
    .onTapGesture { focus.wrappedValue = true }
  }
}
