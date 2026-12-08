#if canImport(UIKit)
  import RoostDomain
  import RoostIdentity
  import SwiftUI

  /// An X draft's or scheduled post's content disclosures. They fold away as in the post
  /// editor, and the folded row lists the ones that are on.
  struct UnsentDisclosureOptions: View {
    @Binding var content: UnsentContent
    let editable: Bool
    @State private var expanded = false
    var body: some View {
      // A disclosure row heading its options, each of which keeps a list row of its own.
      Section {
        DisclosureRowHeader(isExpanded: $expanded, minHeight: nil) {
          VStack(alignment: .leading, spacing: 2) {
            Text("Post options")
            if let summary {
              Text(verbatim: summary).font(.footnote).foregroundStyle(Color.secondary)
            }
          }
          .accessibilityElement(children: .combine)
          .accessibilityIdentifier("unsent-options")
        }
        if expanded {
          Toggle("Made with AI", isOn: disclosure(ai: true)).disabled(!editable)
            .accessibilityIdentifier("unsent-ai")
          Toggle("Paid partnership", isOn: disclosure(ai: false)).disabled(!editable)
            .accessibilityIdentifier("unsent-paid")
        }
      }
    }
    private var summary: String? {
      var parts: [String] = []
      if content.madeWithAI { parts.append(String(localized: "Made with AI")) }
      if content.paidPartnership { parts.append(String(localized: "Paid partnership")) }
      return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
    private func disclosure(ai: Bool) -> Binding<Bool> {
      Binding(
        get: { ai ? content.madeWithAI : content.paidPartnership },
        set: { value in
          var fields = content.fields["content_disclosure_options"]?.objectValue ?? [:]
          let key = ai ? "ai_generated_disclosure" : "advertising_disclosure"
          fields[key] =
            value
            ? (ai
              ? .object([
                "has_ai_generated_media": .bool(true),
                "ai_generated_detection_source": .string("UserDeclared"),
              ]) : .object(["is_paid_promotion": .bool(true)])) : nil
          content.fields["content_disclosure_options"] = fields.isEmpty ? nil : .object(fields)
        })
    }
  }
#endif
