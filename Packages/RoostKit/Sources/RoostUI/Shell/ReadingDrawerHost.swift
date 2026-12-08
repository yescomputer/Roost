package import SwiftUI

/// Where the account drawer stops and how a drag decides whether it stays open.
nonisolated package enum ReadingDrawerLayout {
  /// Fast enough that the drag's direction decides, wherever the drawer is.
  package static let flickVelocity: CGFloat = 500

  /// Most of a phone's width, capped so a wide window or iPad keeps a phone-sized drawer;
  /// wider at accessibility sizes, where the rows need the room.
  package static func width(container: CGFloat, accessibility: Bool) -> CGFloat {
    guard container > 0 else { return 0 }
    return accessibility ? min(container * 0.9, 440) : min(container * 0.8, 320)
  }

  package static func animation(reduceMotion: Bool) -> Animation {
    reduceMotion ? .easeInOut(duration: 0.2) : .snappy(duration: 0.3)
  }

  /// Whether a drag released with the drawer `offset` points open, moving at `velocity`
  /// points per second (positive opens), leaves it open.
  package static func settlesOpen(offset: CGFloat, velocity: CGFloat, width: CGFloat) -> Bool {
    if abs(velocity) >= flickVelocity { return velocity > 0 }
    return width > 0 && offset >= width / 2
  }
}

#if canImport(UIKit)
  import RoostDomain
  import UIKit

  /// Slides the tabs aside for the account drawer, as a push: the whole tab view, bottom bar
  /// included, moves right and dims. Only the drag lives here, so following a finger redraws
  /// this view alone; the tabs and the drawer are built by the shell and reused as they are.
  struct ReadingDrawerHost<Content: View, Drawer: View>: View {
    let navigation: SceneNavigation
    /// Whether the left edge may open the drawer now; asked as a touch begins.
    let canOpen: () -> Bool
    let content: Content
    let drawer: Drawer
    @State private var containerWidth: CGFloat = 0
    /// How far a finger has moved the drawer from where it rests; nil while none does.
    @State private var drag: CGFloat?
    /// The drawer is built on first use and then kept, so opening it again is immediate.
    @State private var built = false
    @Environment(\.dynamicTypeSize) private var dynamicType
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.readingDisplay.pageBackground) private var pageBackground

    private var width: CGFloat {
      ReadingDrawerLayout.width(
        container: containerWidth, accessibility: dynamicType.isAccessibilitySize)
    }

    var body: some View {
      let width = width
      let presented = navigation.drawerPresented
      let offset = min(max((presented ? width : 0) + (drag ?? 0), 0), width)
      let progress = width > 0 ? offset / width : 0
      // With Reduce Motion nothing slides: the drawer fades in over the dimmed tabs.
      let slide = reduceMotion ? 0 : offset
      ZStack(alignment: .topLeading) {
        content
          .overlay {
            if progress > 0 {
              Color.black.opacity(0.3 * progress)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { settle(open: false) }
                .gesture(closingDrag)
                .accessibilityHidden(true)
            }
          }
          .offset(x: slide)
          .accessibilityHidden(presented)
          .gesture(
            DrawerEdgePan(
              enabled: { !navigation.drawerPresented && canOpen() },
              began: {
                built = true
                if reduceMotion { settle(open: true) } else { drag = 0 }
              },
              changed: { translation in
                if !reduceMotion, drag != nil { drag = max(0, translation) }
              },
              ended: { translation, velocity in
                guard !reduceMotion, drag != nil else { return }
                settle(
                  open: ReadingDrawerLayout.settlesOpen(
                    offset: max(0, translation), velocity: velocity, width: width))
              }))
        if built {
          drawer
            .frame(width: width)
            .frame(maxHeight: .infinity, alignment: .top)
            .background { (pageBackground ?? Color(uiColor: .systemBackground)).ignoresSafeArea() }
            // In dark appearances the drawer and the dimmed tabs are the same black; a
            // hairline keeps the drawer's edge.
            .overlay(alignment: .trailing) {
              Color(uiColor: .separator).frame(width: 1 / displayScale)
                .ignoresSafeArea(edges: .vertical)
            }
            .offset(x: reduceMotion ? 0 : offset - width)
            .opacity(reduceMotion ? progress : 1)
            .simultaneousGesture(closingDrag)
            .allowsHitTesting(presented)
            .accessibilityHidden(!presented)
            .accessibilityAddTraits(presented ? .isModal : [])
            .accessibilityAction(.escape) { settle(open: false) }
        }
      }
      .onGeometryChange(for: CGFloat.self) {
        $0.size.width
      } action: {
        containerWidth = $0
      }
      .onChange(of: presented) {
        if presented { built = true }
        drag = nil
        // VoiceOver moves into the drawer when it opens and back to the page when it closes.
        unsafe UIAccessibility.post(notification: .screenChanged, argument: nil)
      }
    }

    /// A leftward drag on the drawer or the dimmed tabs closes it, following the finger.
    private var closingDrag: some Gesture {
      DragGesture(minimumDistance: 12, coordinateSpace: .global)
        .onChanged { value in
          guard navigation.drawerPresented, !reduceMotion else { return }
          let dx = value.translation.width
          if drag == nil, abs(dx) <= abs(value.translation.height) { return }
          drag = min(0, dx)
        }
        .onEnded { value in
          guard navigation.drawerPresented else { return }
          if reduceMotion {
            if value.translation.width < -width / 3 { settle(open: false) }
            return
          }
          guard let drag else { return }
          settle(
            open: ReadingDrawerLayout.settlesOpen(
              offset: width + drag, velocity: value.velocity.width, width: width))
        }
    }

    private func settle(open: Bool) {
      withAnimation(ReadingDrawerLayout.animation(reduceMotion: reduceMotion)) {
        drag = nil
        if open { navigation.presentDrawer() } else { navigation.dismissDrawer() }
      }
    }
  }

  /// The left screen edge on a tab's root page. A page pushed on the tab keeps the edge for the
  /// system's Back gesture: the shell only enables this at the root, where Back has nothing to
  /// do, and a touch it declines never waits on it.
  private struct DrawerEdgePan: UIGestureRecognizerRepresentable {
    let enabled: () -> Bool
    let began: () -> Void
    let changed: (CGFloat) -> Void
    let ended: (_ translation: CGFloat, _ velocity: CGFloat) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIScreenEdgePanGestureRecognizer {
      let recognizer = UIScreenEdgePanGestureRecognizer()
      recognizer.edges = .left
      recognizer.delegate = context.coordinator
      context.coordinator.enabled = enabled
      return recognizer
    }

    func updateUIGestureRecognizer(
      _ recognizer: UIScreenEdgePanGestureRecognizer, context: Context
    ) {
      context.coordinator.enabled = enabled
    }

    func handleUIGestureRecognizerAction(
      _ recognizer: UIScreenEdgePanGestureRecognizer, context: Context
    ) {
      let translation = recognizer.translation(in: recognizer.view).x
      switch recognizer.state {
      case .began: began()
      case .changed: changed(translation)
      case .ended: ended(translation, recognizer.velocity(in: recognizer.view).x)
      case .cancelled, .failed: ended(0, -ReadingDrawerLayout.flickVelocity)
      default: break
      }
    }

    @MainActor final class Coordinator: NSObject, UIGestureRecognizerDelegate {
      var enabled: () -> Bool = { false }

      func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch
      ) -> Bool {
        enabled()
      }

      /// A horizontal list starting at the edge, such as Home's timeline strip, scrolls only
      /// once the edge has let the touch go.
      func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy other: UIGestureRecognizer
      ) -> Bool {
        other.view is UIScrollView
      }
    }
  }
#endif
