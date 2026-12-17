import SwiftUI

/// One text of an editor's form (a profile's name or bio, a list's name or description): its name
/// above in the caption step, the field, and its length under the field's trailing end while the
/// field has focus or the text nears or passes its limit. Past the limit the count turns red; the
/// reason the form cannot be saved is a failure `StatusRow` in the section's footer, in every
/// editor alike. At accessibility sizes the parts stay stacked, so nothing truncates.
struct EditorField<Input: View>: View {
  let title: LocalizedStringKey
  let count: Int
  let limit: Int
  /// Whether the field has focus, so its length shows while it is edited.
  var focused = false
  var countIdentifier: String? = nil
  @ViewBuilder let input: Input

  /// The length shows this many characters before the limit even without focus.
  static var nearLimit: Int { 10 }

  var body: some View {
    VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
      Text(title).font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
      input
      if focused || count >= limit - Self.nearLimit {
        Text(verbatim: "\(count) / \(limit)")
          .font(.caption).monospacedDigit()
          .foregroundStyle(count > limit ? Color.red : Color.secondary)
          .frame(maxWidth: .infinity, alignment: .trailing)
          .accessibilityLabel(Text("\(count) / \(limit) characters"))
          .accessibilityIdentifier(countIdentifier ?? "editor-field-count")
      }
    }
    .padding(.vertical, ReadingStyle.lineGap)
  }
}
