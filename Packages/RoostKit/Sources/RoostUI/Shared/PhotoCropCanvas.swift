#if canImport(UIKit)
  import CoreGraphics
  import SwiftUI
  import UIKit

  /// The crop canvas's own marks: the dim outside the kept area (darker than the 35% under
  /// glass, since here it shows what is cut away), the handles and frame line, and its height
  /// on a landscape phone.
  nonisolated enum PhotoCropMetrics {
    static let dim: CGFloat = 0.55
    static let handle: CGFloat = 12
    static let frameLine: CGFloat = 2
    static let compactHeight: CGFloat = 180
    /// Dark around the photo, so the white frame and handles show on a white one, too.
    static let margin: CGFloat = 16
  }

  struct PhotoCropCanvas: View {
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    let image: UIImage
    let sourceSize: CGSize
    let aspect: PhotoCropAspect
    @Binding var selection: CGRect
    /// An avatar's crop: what is kept is the circle the profile shows, so outside it is dimmed.
    var circular = false
    @State private var activeHandle: PhotoCropHandle?
    @State private var initialSelection = CGRect.zero
    @GestureState private var dragging = false

    var body: some View {
      Image(uiImage: image).resizable().scaledToFit()
        .accessibilityIdentifier("media-edit-photo-preview")
        .overlay {
          GeometryReader { geometry in
            let imageFrame = PhotoCropGeometry.imageFrame(source: sourceSize, canvas: geometry.size)
            let selected = CGRect(
              x: imageFrame.minX + selection.minX * imageFrame.width,
              y: imageFrame.minY + selection.minY * imageFrame.height,
              width: selection.width * imageFrame.width,
              height: selection.height * imageFrame.height)
            ZStack(alignment: .topLeading) {
              Path { path in
                path.addRect(imageFrame)
                if circular { path.addEllipse(in: selected) } else { path.addRect(selected) }
              }.fill(.black.opacity(PhotoCropMetrics.dim), style: FillStyle(eoFill: true))
                .allowsHitTesting(false)
              Rectangle().fill(.clear).contentShape(Rectangle())
                .frame(width: selected.width, height: selected.height)
                .position(x: selected.midX, y: selected.midY)
                .gesture(drag(.move, imageSize: imageFrame.size))
                .accessibilityElement().accessibilityLabel("Move crop selection")
                .accessibilityIdentifier("media-edit-crop-move")
              cropLines(selected).allowsHitTesting(false)
              ForEach(PhotoCropHandle.allCases.filter { $0 != .move }, id: \.self) { handle in
                Circle().fill(.white)
                  .frame(width: PhotoCropMetrics.handle, height: PhotoCropMetrics.handle)
                  .shadow(color: .black.opacity(0.8), radius: 1)
                  .frame(width: ReadingStyle.minimumTap, height: ReadingStyle.minimumTap)
                  .contentShape(Rectangle())
                  .position(
                    x: handle.horizontal < 0
                      ? selected.minX : handle.horizontal > 0 ? selected.maxX : selected.midX,
                    y: handle.vertical < 0
                      ? selected.minY : handle.vertical > 0 ? selected.maxY : selected.midY
                  )
                  .gesture(drag(handle, imageSize: imageFrame.size))
                  .accessibilityElement().accessibilityLabel(handle.title)
                  .accessibilityIdentifier("media-edit-crop-" + handle.rawValue)
              }
            }.coordinateSpace(name: "photo-crop-canvas")
          }
        }
        .frame(
          maxHeight: verticalSizeClass == .compact
            ? PhotoCropMetrics.compactHeight : ReadingStyle.mediaMaximumHeight
        )
        .padding(PhotoCropMetrics.margin).frame(maxWidth: .infinity)
        .background(.black, in: RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius))
        .onChange(of: dragging) { if !dragging { activeHandle = nil } }
    }

    private func cropLines(_ selected: CGRect) -> some View {
      ZStack {
        Rectangle().stroke(.white, lineWidth: PhotoCropMetrics.frameLine)
          .shadow(color: .black.opacity(0.6), radius: 1)
          .frame(width: selected.width, height: selected.height)
          .position(x: selected.midX, y: selected.midY)
        if circular {
          Circle().stroke(.white, lineWidth: PhotoCropMetrics.frameLine)
            .frame(width: selected.width, height: selected.height)
            .position(x: selected.midX, y: selected.midY)
        }
        Path { path in
          for fraction in [CGFloat(1) / 3, CGFloat(2) / 3] {
            let x = selected.minX + selected.width * fraction
            let y = selected.minY + selected.height * fraction
            path.move(to: CGPoint(x: x, y: selected.minY))
            path.addLine(to: CGPoint(x: x, y: selected.maxY))
            path.move(to: CGPoint(x: selected.minX, y: y))
            path.addLine(to: CGPoint(x: selected.maxX, y: y))
          }
        }.stroke(.white.opacity(0.8), lineWidth: 0.5)
          .shadow(color: .black.opacity(0.6), radius: 0.5)
          // The thirds show only while a finger moves the crop, as in Photos; they fade (the
          // path itself follows the finger at once).
          .animation(ReadingStyle.fade) { $0.opacity(dragging ? 1 : 0) }
      }
    }

    private func drag(_ handle: PhotoCropHandle, imageSize: CGSize) -> some Gesture {
      DragGesture(minimumDistance: 0, coordinateSpace: .named("photo-crop-canvas"))
        .updating($dragging) { _, active, _ in active = true }
        .onChanged { value in
          if activeHandle != handle {
            activeHandle = handle
            initialSelection = selection
          }
          selection = PhotoCropGeometry(source: sourceSize).drag(
            handle, from: initialSelection,
            translation: value.translation, imageSize: imageSize, aspect: aspect)
        }
        .onEnded { _ in activeHandle = nil }
    }
  }
#endif
