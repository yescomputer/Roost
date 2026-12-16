#if canImport(UIKit)
  import Foundation
  import RoostDomain
  import RoostIdentity
  import SwiftUI

  /// The parts of an X draft thread. Each part keeps an identity from `partIDs`, which the editor
  /// holds in step with `thread_tweets`, so removing a part keeps the editors after it (their
  /// focus and caret) instead of shifting them by position.
  struct UnsentThreadSection: View {
    @Binding var content: UnsentContent
    @Binding var partIDs: [UUID]
    let parts: [[String: JSONValue]]
    let editable: Bool
    let metrics: UnsentEditorMetrics

    var body: some View {
      Section("Thread") {
        ForEach(Array(zip(partIDs, parts.indices)), id: \.0) { partID, index in
          ZStack(alignment: .topLeading) {
            if parts[index]["status"]?.stringValue?.isEmpty != false {
              Text("What would you like to share?").foregroundStyle(.secondary)
                .padding(.top, 8).padding(.leading, 5).allowsHitTesting(false)
            }
            TextEditor(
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
                })
            ).scrollContentBackground(.hidden).frame(minHeight: 70).disabled(!editable)
              .accessibilityIdentifier(
                "unsent-thread-text-\(index)")
          }
          HStack {
            Button(role: .destructive) {
              var values = content.fields["thread_tweets"]?.arrayValue ?? []
              guard values.indices.contains(index), partIDs.indices.contains(index)
              else { return }
              values.remove(at: index)
              partIDs.remove(at: index)
              content.fields["thread_tweets"] = .array(values)
            } label: {
              Label("Remove post", systemImage: "trash").labelStyle(.iconOnly)
                .frame(minWidth: 45, minHeight: 45).contentShape(Rectangle())
            }.buttonStyle(.borderless).disabled(!editable)
              .accessibilityIdentifier("unsent-thread-remove-\(index)")
            Spacer()
            UnsentThreadPartRemainingCount(
              metrics: metrics,
              partID: partID,
              text: parts[index]["status"]?.stringValue ?? "",
              partIDs: partIDs,
              identifier: "unsent-thread-remaining-\(index)")
          }.alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        }
        Button("Add a post to the thread") {
          var values = content.fields["thread_tweets"]?.arrayValue ?? []
          values.append(.object(["status": .string(""), "media_ids": .array([])]))
          partIDs.append(UUID())
          content.fields["thread_tweets"] = .array(values)
        }.disabled(
          !editable || content.replyTo != nil || content.quoteURL != nil || parts.count >= 24
        )
        .reportComposerFrame("unsent-add-thread")
        .accessibilityIdentifier("unsent-add-thread")
      }
    }
  }
#endif
