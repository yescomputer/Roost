#if canImport(UIKit)
  import Foundation
  import RoostDomain
  import RoostIdentity
  import SwiftUI

  /// The parts of an X draft thread, laid out as the thread editor lays out its parts: the
  /// account's avatar and the conversation line beside each, the text in the post editor's own
  /// editor, a × to take a part out, and "Add to thread…" last. Each part keeps an identity from
  /// `partIDs`, which the editor holds in step with `thread_tweets`, so removing a part keeps
  /// the editors after it (their focus and caret) instead of shifting them by position.
  struct UnsentThreadSection: View {
    @Binding var content: UnsentContent
    @Binding var partIDs: [UUID]
    let parts: [[String: JSONValue]]
    let owner: AccountRef
    let editable: Bool
    /// Reports which part has the keyboard, so the tools count that part.
    let focusChanged: (UUID, Bool) -> Void

    var body: some View {
      ForEach(Array(zip(partIDs, parts.indices)), id: \.0) { partID, index in
        ComposerThreadColumn(owner: owner) {
          ComposerThreadTitle(owner: owner) {
            Button {
              var values = content.fields["thread_tweets"]?.arrayValue ?? []
              guard values.indices.contains(index), partIDs.indices.contains(index)
              else { return }
              values.remove(at: index)
              partIDs.remove(at: index)
              content.fields["thread_tweets"] = .array(values)
            } label: {
              Label("Remove post", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                .symbolRenderingMode(.hierarchical).foregroundStyle(.secondary)
                .overhangingTarget(alignment: .trailing)
            }
            .buttonStyle(.plain).disabled(!editable)
            .accessibilityIdentifier("unsent-thread-remove-\(index)")
          }
          .accessibilityLabel(Text("Part \(index + 2)"))
          ComposerPlainTextEditor(
            text: Binding(
              get: {
                guard let parts = content.thread, parts.indices.contains(index) else {
                  return ""
                }
                return parts[index]["status"]?.stringValue ?? ""
              },
              set: { text in
                var values = content.fields["thread_tweets"]?.arrayValue ?? []
                guard values.indices.contains(index), var fields = values[index].objectValue
                else { return }
                fields["status"] = .string(text)
                values[index] = .object(fields)
                content.fields["thread_tweets"] = .array(values)
              }),
            identifier: "unsent-thread-text-\(index)",
            focusChanged: { focusChanged(partID, $0) }
          )
          .disabled(!editable)
        }
      }
      ComposerAddToThreadRow(owner: owner) {
        var values = content.fields["thread_tweets"]?.arrayValue ?? []
        values.append(.object(["status": .string(""), "media_ids": .array([])]))
        partIDs.append(UUID())
        content.fields["thread_tweets"] = .array(values)
      }
      .disabled(
        !editable || content.replyTo != nil || content.quoteURL != nil || parts.count >= 24
      )
      .reportComposerFrame("unsent-add-thread")
      .accessibilityIdentifier("unsent-add-thread")
    }
  }
#endif
