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

  /// Whether a drag released with the drawer `offset` points open, moving at `velocity`
  /// points per second (positive opens), leaves it open.
  package static func settlesOpen(offset: CGFloat, velocity: CGFloat, width: CGFloat) -> Bool {
    if abs(velocity) >= flickVelocity { return velocity > 0 }
    return width > 0 && offset >= width / 2
  }

  /// How far the drawer is moved while `offset` points of its `width` show. It is laid out
  /// inside the leading safe area (a phone in landscape), so closed it moves that much further
  /// to leave the screen.
  package static func drawerShift(offset: CGFloat, width: CGFloat, leadingInset: CGFloat)
    -> CGFloat
  {
    let inset = max(0, leadingInset)
    guard width > 0 else { return -inset }
    return offset - width - inset * (1 - min(1, max(0, offset / width)))
  }

  /// The speed a released drawer carries into its settling spring, as a fraction of the
  /// distance left per second (`ReadingStyle.motion(reduced:velocity:)`): the finger's speed
  /// toward where the drawer settles, none when it was moving away, capped so a release right
  /// at the end does not overshoot.
  package static func releaseVelocity(
    offset: CGFloat, velocity: CGFloat, width: CGFloat, open: Bool
  ) -> Double {
    let remaining = abs((open ? width : 0) - offset)
    let toward = open ? velocity : -velocity
    guard remaining >= 1, toward > 0 else { return 0 }
    return min(Double(toward / remaining), 12)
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
    @State private var leadingInset: CGFloat = 0
    /// How far a finger has moved the drawer from where it rests; nil while none does.
    @State private var drag: CGFloat?
    /// Where the drawer rests. It follows `navigation.drawerPresented` with the motion whoever
    /// opens or closes it (the picture, a drawer row, a link, a shortcut, a key command), and
    /// only the drawer and the dimming move: the same change's tab switch or push does not.
    @State private var open = false
    /// The drawer is built after the first idle second, or on first use, and then kept, so it
    /// slides in rather than appearing in place, and opening it again is immediate.
    @State private var built = false
    /// Opening was asked before the drawer was built: it slides in once it exists.
    @State private var openOnceBuilt = false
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
      let offset = min(max((open ? width : 0) + (drag ?? 0), 0), width)
      let progress = width > 0 ? offset / width : 0
      // With Reduce Motion nothing slides: the drawer fades in over the dimmed tabs.
      let shift = ReadingDrawerLayout.drawerShift(
        offset: offset, width: width, leadingInset: leadingInset)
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
                let offset = max(0, translation)
                let open = ReadingDrawerLayout.settlesOpen(
                  offset: offset, velocity: velocity, width: width)
                settle(
                  open: open,
                  velocity: ReadingDrawerLayout.releaseVelocity(
                    offset: offset, velocity: velocity, width: width, open: open))
              }))
        if built {
          drawer
            .frame(width: width)
            .frame(maxHeight: .infinity, alignment: .top)
            .background { (pageBackground ?? Color(uiColor: .systemBackground)).ignoresSafeArea() }
            // In dark appearances the drawer and the dimmed tabs are the same black; a
            // hairline keeps the drawer's edge.
            .overlay(alignment: .trailing) {
              Rectangle().fill(.separator.opacity(ReadingStyle.hairlineOpacity))
                .frame(width: 1 / max(1, displayScale))
                .ignoresSafeArea(edges: .vertical)
            }
            .offset(x: reduceMotion ? 0 : shift)
            .opacity(reduceMotion ? progress : 1)
            .simultaneousGesture(closingDrag)
            .allowsHitTesting(presented)
            .accessibilityHidden(!presented)
            .accessibilityAddTraits(presented ? .isModal : [])
            .accessibilityAction(.escape) { settle(open: false) }
            .onAppear {
              // Laid out closed first, so the opening that waited for it slides.
              guard openOnceBuilt else { return }
              openOnceBuilt = false
              move(to: navigation.drawerPresented, velocity: 0)
            }
        }
      }
      .onGeometryChange(for: CGFloat.self) {
        $0.size.width
      } action: {
        containerWidth = $0
      }
      .onGeometryChange(for: CGFloat.self) {
        $0.safeAreaInsets.leading
      } action: {
        leadingInset = $0
      }
      .task {
        try? await Task.sleep(for: .seconds(1))
        built = true
      }
      .onChange(of: presented) {
        move(to: presented, velocity: 0)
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
          let offset = width + drag
          let open = ReadingDrawerLayout.settlesOpen(
            offset: offset, velocity: value.velocity.width, width: width)
          settle(
            open: open,
            velocity: ReadingDrawerLayout.releaseVelocity(
              offset: offset, velocity: value.velocity.width, width: width, open: open))
        }
    }

    /// A finger or a tap here decides: the scene learns at once, the drawer carries on from
    /// the finger's speed.
    private func settle(open target: Bool, velocity: Double = 0) {
      move(to: target, velocity: velocity)
      if target { navigation.presentDrawer() } else { navigation.dismissDrawer() }
    }

    private func move(to target: Bool, velocity: Double) {
      guard target != open || drag != nil else { return }
      if target, !built {
        built = true
        openOnceBuilt = true
        return
      }
      withAnimation(
        ReadingStyle.motion(reduced: reduceMotion, velocity: velocity),
        completionCriteria: .logicallyComplete
      ) {
        drag = nil
        open = target
      } completion: {
        if open == target { navigation.drawerSettled(open: target) }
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

      /// A horizontal list starting at the edge, such as a page's strip of choices, scrolls only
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
