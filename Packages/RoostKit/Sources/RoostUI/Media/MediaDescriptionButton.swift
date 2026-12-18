import SwiftUI

/// ALT is post content metadata, available to every reader without saving the image.
struct MediaDescriptionButton: View {
  let description: String?
  /// Photos keep their own title; a GIF's or video's description is named for media.
  var isImage = true
  /// Where the badge sits in its 44 pt target: in the media's corner it hugs that corner, so the
  /// target reaches inward over the media; in a row of controls it is centred.
  var placement: Alignment = .bottomTrailing
  /// Inside a glass capsule of controls (the gallery's bar) the capsule is its background, so
  /// it is plain text there instead of glass inside glass.
  var inCapsule = false
  @State private var showing = false
  var body: some View {
    if let description, !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      Button {
        showing = true
      } label: {
        // Capital Latin letters read better with a little tracking at badge size.
        Group {
          if inCapsule {
            Text("ALT").tracking(0.4).font(.subheadline.weight(.semibold))
          } else {
            Text("ALT").tracking(0.4).mediaControlLabel()
          }
        }
        .minimumTapTarget(alignment: placement)
      }
      .buttonStyle(.plain).accessibilityIdentifier("media-alt-description")
      .sheet(isPresented: $showing) {
        MediaDescriptionSheetView(
          description: description, isImage: isImage, onClose: { showing = false })
      }
    }
  }
}

/// Shared ALT description sheet presented by both SwiftUI `MediaDescriptionButton` and native
/// UIKit media tiles.
struct MediaDescriptionSheetView: View {
  let description: String
  var isImage = true
  let onClose: () -> Void
  @State private var descriptionHeight: CGFloat = 0
  @State private var copied = 0

  var body: some View {
    NavigationStack {
      ScrollView {
        Text(description).textSelection(.enabled).frame(
          maxWidth: .infinity, alignment: .leading
        ).fixedSize(horizontal: false, vertical: true).padding(ReadingStyle.pageInset)
          .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) {
            descriptionHeight = $0
          }
      }
      .navigationTitle(isImage ? "Photo description" : "Media description")
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
      #endif
      .toolbar {
        // A panel for reading closes, as the other viewing panels do.
        ToolbarItem(placement: .cancellationAction) { ModalCloseButton(action: onClose) }
        ToolbarItem(placement: .primaryAction) {
          Button("Copy description", systemImage: "doc.on.doc") {
            ReadingClipboard.copy(description)
            copied &+= 1
          }
          .secondaryToolbarTool()
          .accessibilityIdentifier("media-alt-copy")
        }
      }
      .sensoryFeedback(.success, trigger: copied)
    }
    .accessibilityIdentifier("media-description-sheet")
    .presentationDetents([.height(min(420, max(160, descriptionHeight + 100))), .large])
    .presentationDragIndicator(.visible)
  }
}
