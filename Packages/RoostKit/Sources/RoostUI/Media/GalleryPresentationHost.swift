import Foundation
import Observation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

/// Attaches a zero-chrome UIKit anchor view behind a media tile so the owning reading list
/// controller can resolve live zoom-transition source views on both presentation and dismissal.
/// No-op on non-UIKit platforms.
struct GalleryZoomAnchorModifier: ViewModifier {
  let identities: [ReadingZoomIdentity]
  let scope: ReadingZoomScope?
  let cornerRadius: CGFloat

  init(
    identity: ReadingZoomIdentity?,
    scope: ReadingZoomScope?,
    cornerRadius: CGFloat = ReadingStyle.mediaRadius
  ) {
    self.identities = identity.map { [$0] } ?? []
    self.scope = scope
    self.cornerRadius = cornerRadius
  }

  init(
    identities: [ReadingZoomIdentity],
    scope: ReadingZoomScope?,
    cornerRadius: CGFloat = ReadingStyle.mediaRadius
  ) {
    self.identities = identities
    self.scope = scope
    self.cornerRadius = cornerRadius
  }

  func body(content: Content) -> some View {
    #if canImport(UIKit)
      content.background {
        if !identities.isEmpty, let scope {
          GalleryZoomAnchorBackground(
            identities: identities, scope: scope, cornerRadius: cornerRadius)
        }
      }
    #else
      content
    #endif
  }
}

/// Bridges live interaction and playback state between `MediaGalleryView` and its UIKit
/// presentation host without creating retain cycles.
@MainActor
final class GalleryPresentationBridge {
  var isCurrentPhotoZoomed = false
  var hasInternalOverlay = false
  weak var playback: GalleryPlaybackModel?
  var onSelectionChanged: ((MediaIdentity) -> Void)?
  var onRequestDismiss: (() -> Void)?

  var isHoldingPlaybackRate: Bool {
    playback?.isHoldingPlaybackRate == true
  }

  var isNativeFullScreen: Bool {
    playback?.nativeFullScreen == true
  }

  func notifySelectionChanged(_ id: MediaIdentity) {
    isCurrentPhotoZoomed = false
    onSelectionChanged?(id)
  }

  func requestDismiss() {
    onRequestDismiss?()
  }

  func performFinalCleanup() {
    playback?.stop()
  }

  func clearCallbacks() {
    onSelectionChanged = nil
    onRequestDismiss = nil
  }
}

#if canImport(UIKit)
  /// Weak registry of media tile anchor views owned by a single `TimelineCollectionViewController`.
  @MainActor
  final class TimelineGalleryZoomRegistry {
    private struct Entry {
      weak var view: UIView?
      let token: UUID
      weak var scope: ReadingZoomScope?
    }

    private var entries: [ReadingZoomIdentity: Entry] = [:]

    func register(
      identities: [ReadingZoomIdentity],
      view: UIView,
      token: UUID,
      scope: ReadingZoomScope
    ) {
      for identity in identities {
        entries[identity] = Entry(view: view, token: token, scope: scope)
      }
    }

    func unregister(identities: [ReadingZoomIdentity], token: UUID) {
      for identity in identities {
        if entries[identity]?.token == token {
          entries.removeValue(forKey: identity)
        }
      }
    }

    func removeAll() {
      entries.removeAll()
    }

    func anchorView(for identity: ReadingZoomIdentity) -> UIView? {
      guard let entry = entries[identity] else { return nil }
      guard let view = entry.view else {
        entries.removeValue(forKey: identity)
        return nil
      }
      return view
    }

    /// Resolves a registered anchor view if and only if its enclosing cell is still live and
    /// visible in `collectionView` and its bounds intersect `visibleRect` (after optionally
    /// scrolling an enclosing horizontal carousel so the current item is on screen).
    func resolveVisibleAnchor(
      for identity: ReadingZoomIdentity,
      in collectionView: UICollectionView,
      visibleRect: CGRect,
      validItems: Set<TimelineListItemID>,
      syncCarousel: Bool,
      alignCarouselToLeading: Bool
    ) -> UIView? {
      guard let anchor = anchorView(for: identity) else { return nil }
      guard anchor.isDescendant(of: collectionView),
        !anchor.isHidden, anchor.alpha > 0.01,
        anchor.bounds.width > 0, anchor.bounds.height > 0
      else { return nil }

      var enclosingCell: UICollectionViewCell?
      var nestedScrollView: UIScrollView?
      var cursor = anchor.superview
      while let current = cursor {
        if current.isHidden || current.alpha <= 0.01 { return nil }
        if enclosingCell == nil, let cell = current as? UICollectionViewCell {
          enclosingCell = cell
        }
        if current === collectionView { break }
        if nestedScrollView == nil, let scroll = current as? UIScrollView {
          nestedScrollView = scroll
        }
        cursor = current.superview
      }

      guard let enclosingCell,
        collectionView.visibleCells.contains(where: { $0 === enclosingCell })
      else { return nil }

      if let hosted = enclosingCell as? TimelineHostedCollectionCell {
        guard let itemID = hosted.hostedItemID, validItems.contains(itemID) else { return nil }
      } else if let native = enclosingCell as? TimelineNativePostCell {
        guard let itemID = native.boundItemID, validItems.contains(itemID) else { return nil }
      }

      if syncCarousel, let horizontalScroll = nestedScrollView,
        horizontalScroll.contentSize.width > horizontalScroll.bounds.width + 1
      {
        horizontalScroll.layoutIfNeeded()
        let itemInScroll = anchor.convert(anchor.bounds, to: horizontalScroll)
        let scrollVisibleBounds = horizontalScroll.bounds
        let visibleX = itemInScroll.intersection(scrollVisibleBounds)
        let alreadyWellVisible =
          !visibleX.isNull && itemInScroll.width > 0
          && (visibleX.width / itemInScroll.width) >= 0.8
        if alignCarouselToLeading || !alreadyWellVisible {
          let isRTL = horizontalScroll.effectiveUserInterfaceLayoutDirection == .rightToLeft
          if let targetX = GalleryTransitionPolicy.carouselTargetOffsetX(
            itemMinX: itemInScroll.minX,
            itemMaxX: itemInScroll.maxX,
            contentWidth: horizontalScroll.contentSize.width,
            viewportWidth: horizontalScroll.bounds.width,
            contentInsetLeft: horizontalScroll.adjustedContentInset.left,
            contentInsetRight: horizontalScroll.adjustedContentInset.right,
            isRTL: isRTL),
            abs(horizontalScroll.contentOffset.x - targetX) > 1
          {
            horizontalScroll.setContentOffset(
              CGPoint(x: targetX, y: horizontalScroll.contentOffset.y), animated: false)
            horizontalScroll.layoutIfNeeded()
          }
        }
      }

      let anchorFrameInList = anchor.convert(anchor.bounds, to: collectionView)
      let enclosingClipRect = nestedScrollView.map { $0.convert($0.bounds, to: collectionView) }
      guard
        GalleryTransitionPolicy.isAnchorVisibleOnScreen(
          anchorFrameInList: anchorFrameInList,
          visibleListRect: visibleRect,
          enclosingClipRect: enclosingClipRect)
      else { return nil }

      return anchor
    }
  }

  private struct GalleryZoomAnchorBackground: View {
    let identities: [ReadingZoomIdentity]
    let scope: ReadingZoomScope
    let cornerRadius: CGFloat
    @Environment(\.postContext.galleryZoomRegistry) private var registry

    var body: some View {
      if let registry {
        GalleryZoomAnchorRepresentable(
          identities: identities,
          scope: scope,
          registry: registry,
          cornerRadius: cornerRadius)
      }
    }
  }

  @MainActor
  private struct GalleryZoomAnchorRepresentable: UIViewRepresentable {
    let identities: [ReadingZoomIdentity]
    let scope: ReadingZoomScope
    let registry: TimelineGalleryZoomRegistry
    let cornerRadius: CGFloat

    func makeCoordinator() -> Registration { Registration() }

    func makeUIView(context: Context) -> UIView {
      let view = UIView()
      view.backgroundColor = .clear
      view.isUserInteractionEnabled = false
      view.isAccessibilityElement = false
      view.accessibilityElementsHidden = true
      view.layer.cornerRadius = cornerRadius
      view.layer.cornerCurve = .continuous
      context.coordinator.update(
        view: view, identities: identities, scope: scope, registry: registry)
      return view
    }

    func updateUIView(_ view: UIView, context: Context) {
      if abs(view.layer.cornerRadius - cornerRadius) > 0.5 {
        view.layer.cornerRadius = cornerRadius
      }
      context.coordinator.update(
        view: view, identities: identities, scope: scope, registry: registry)
    }

    static func dismantleUIView(_ view: UIView, coordinator: Registration) {
      coordinator.detach()
    }

    @MainActor final class Registration {
      private let token = UUID()
      private weak var activeRegistry: TimelineGalleryZoomRegistry?
      private var registeredIdentities: [ReadingZoomIdentity] = []

      func update(
        view: UIView,
        identities: [ReadingZoomIdentity],
        scope: ReadingZoomScope,
        registry: TimelineGalleryZoomRegistry
      ) {
        if activeRegistry !== registry || registeredIdentities != identities {
          detach()
          activeRegistry = registry
          registeredIdentities = identities
        }
        registry.register(identities: identities, view: view, token: token, scope: scope)
      }

      func detach() {
        if !registeredIdentities.isEmpty {
          activeRegistry?.unregister(identities: registeredIdentities, token: token)
        }
        activeRegistry = nil
        registeredIdentities = []
      }
    }
  }

  /// Observable environment container updated in place by the presenting reading controller so
  /// live changes (`scenePhase`, `networkPath`, `readingDisplay`, account ownership) flow into
  /// the hosted `MediaGalleryView` without replacing `rootView` or resetting `@State`.
  @MainActor
  @Observable
  final class GalleryHostedEnvironmentBox {
    var environment: TimelineHostedEnvironment
    var locale: Locale

    init(environment: TimelineHostedEnvironment, locale: Locale) {
      self.environment = environment
      self.locale = locale
    }

    func update(environment: TimelineHostedEnvironment, locale: Locale) {
      self.environment = environment
      self.locale = locale
    }
  }

  struct GalleryHostedRootView: View {
    let item: GalleryItem
    let images: any ImageLoading
    let mediaEnvironment: MediaEnvironment
    let environmentBox: GalleryHostedEnvironmentBox
    let bridge: GalleryPresentationBridge

    var body: some View {
      let env = environmentBox.environment
      MediaGalleryView(
        item: item,
        images: images,
        environment: mediaEnvironment,
        bridge: bridge,
        onDismiss: { [weak bridge] in
          bridge?.requestDismiss()
        }
      )
      .accessibilityIdentifier("gallery-container")
      .environment(\.readingDisplay, env.readingDisplay)
      .environment(\.readingServices, env.readingServices)
      .environment(\.readingDiagnostics, env.readingDiagnostics)
      .environment(\.timelinePageVisible, env.timelinePageVisible)
      .environment(\.timelineOverlayPresented, env.timelineOverlayPresented)
      .environment(\.networkPath, env.networkPath)
      .environment(\.openURL, env.openURL)
      .environment(\.locale, environmentBox.locale)
      .tint(env.tint)
    }
  }

  /// Full-screen UIKit host controller for `MediaGalleryView`.
  /// Embeds a plain `UIHostingController` so SwiftUI's `NavigationStack` creates its native
  /// `UINavigationController` and top bar reliably, uses UIKit's `.zoom` transition when a valid
  /// source view is available, and installs a single minimal downward-drag fallback recognizer
  /// when presented without a zoom transition (such as media deep links or Reduce Motion).
  @MainActor
  final class GalleryHostingController: UIViewController, UIGestureRecognizerDelegate {
    let item: GalleryItem
    let bridge: GalleryPresentationBridge
    let environmentBox: GalleryHostedEnvironmentBox
    let usesZoomTransition: Bool
    let hostingController: UIHostingController<GalleryHostedRootView>
    var onWillDismiss: ((UUID, Bool) -> Void)?
    var onDidDismiss: ((UUID) -> Void)?

    private(set) var fallbackDismissPanRecognizer: UIPanGestureRecognizer?
    private var didNotifyDismiss = false
    /// The page already left the screen under the finger (a drag past the threshold without
    /// the zoom transition), so dismissing it plays no second animation.
    private(set) var dismissesWithoutAnimation = false

    init(
      item: GalleryItem,
      images: any ImageLoading,
      mediaEnvironment: MediaEnvironment,
      environmentBox: GalleryHostedEnvironmentBox,
      bridge: GalleryPresentationBridge,
      usesZoomTransition: Bool
    ) {
      self.item = item
      self.bridge = bridge
      self.environmentBox = environmentBox
      self.usesZoomTransition = usesZoomTransition
      let root = GalleryHostedRootView(
        item: item,
        images: images,
        mediaEnvironment: mediaEnvironment,
        environmentBox: environmentBox,
        bridge: bridge)
      self.hostingController = UIHostingController(rootView: root)
      super.init(nibName: nil, bundle: nil)
      modalPresentationStyle = .fullScreen
      modalPresentationCapturesStatusBarAppearance = true
      overrideUserInterfaceStyle = .dark
    }

    @available(*, unavailable)
    @MainActor @objc dynamic required init?(coder aDecoder: NSCoder) {
      fatalError("init(coder:) is not implemented")
    }

    override var childForStatusBarHidden: UIViewController? { hostingController }
    override var childForStatusBarStyle: UIViewController? { hostingController }
    override var childForHomeIndicatorAutoHidden: UIViewController? { hostingController }
    override var childForScreenEdgesDeferringSystemGestures: UIViewController? {
      hostingController
    }

    override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = .black
      addChild(hostingController)
      hostingController.view.backgroundColor = .black
      hostingController.view.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(hostingController.view)
      NSLayoutConstraint.activate([
        hostingController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
        hostingController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        hostingController.view.topAnchor.constraint(equalTo: view.topAnchor),
        hostingController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      ])
      hostingController.didMove(toParent: self)
      if !usesZoomTransition {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleFallbackDismissPan))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        view.addGestureRecognizer(pan)
        fallbackDismissPanRecognizer = pan
      }
    }

    override func viewWillDisappear(_ animated: Bool) {
      super.viewWillDisappear(animated)
      guard isBeingDismissed else { return }
      onWillDismiss?(item.id, true)
      guard let coordinator = transitionCoordinator else { return }
      coordinator.animate(alongsideTransition: nil) { [weak self] context in
        guard let self else { return }
        if context.isCancelled {
          self.onWillDismiss?(self.item.id, false)
        } else {
          self.finalizeDismissalIfNeeded()
        }
      }
    }

    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      if isBeingDismissed || presentingViewController == nil {
        finalizeDismissalIfNeeded()
      }
    }

    override var keyCommands: [UIKeyCommand]? {
      guard presentedViewController == nil else { return nil }
      return [
        UIKeyCommand(
          input: UIKeyCommand.inputEscape,
          modifierFlags: [],
          action: #selector(handleEscapeKey))
      ]
    }

    var allowsInteractiveDismissNow: Bool {
      GalleryTransitionPolicy.shouldAllowInteractiveDismiss(
        mediaKind: item.media.kind,
        isCurrentPhotoZoomed: bridge.isCurrentPhotoZoomed,
        isHoldingPlaybackRate: bridge.isHoldingPlaybackRate,
        isNativeFullScreen: bridge.isNativeFullScreen,
        hasPresentedOverlay: presentedViewController != nil || bridge.hasInternalOverlay)
    }

    func finalizeDismissalIfNeeded() {
      guard !didNotifyDismiss else { return }
      didNotifyDismiss = true
      bridge.performFinalCleanup()
      bridge.clearCallbacks()
      onWillDismiss = nil
      let callback = onDidDismiss
      onDidDismiss = nil
      callback?(item.id)
    }

    @objc private func handleEscapeKey() {
      bridge.requestDismiss()
    }

    // MARK: - Non-Zoom Fallback Drag-to-Dismiss

    func gestureRecognizer(
      _ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch
    ) -> Bool {
      guard gestureRecognizer === fallbackDismissPanRecognizer else { return true }
      var cursor = touch.view
      while let current = cursor {
        if current is UIControl { return false }
        if current === view { break }
        cursor = current.superview
      }
      return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
      guard gestureRecognizer === fallbackDismissPanRecognizer,
        let pan = fallbackDismissPanRecognizer
      else { return true }
      guard allowsInteractiveDismissNow else { return false }
      let coordinateView = view.superview ?? view
      let velocity = pan.velocity(in: coordinateView)
      let translation = pan.translation(in: coordinateView)
      let direction = (abs(velocity.x) > 1 || abs(velocity.y) > 1) ? velocity : translation
      return GalleryPhotoZoomPolicy.shouldBeginDragDismiss(
        allowsDragDismiss: true,
        zoomScale: bridge.isCurrentPhotoZoomed ? 2 : GalleryPhotoZoomPolicy.minimumScale,
        direction: direction)
    }

    @objc private func handleFallbackDismissPan(_ recognizer: UIPanGestureRecognizer) {
      let reduceMotion = unsafe UIAccessibility.isReduceMotionEnabled
      guard allowsInteractiveDismissNow else {
        resetFallbackTransform(animated: !reduceMotion)
        return
      }
      let coordinateView = view.superview ?? view
      let translation = recognizer.translation(in: coordinateView)
      let velocity = recognizer.velocity(in: coordinateView)
      switch recognizer.state {
      case .changed:
        // The page follows the finger down and the media shrinks a little as it goes; under
        // Reduce Motion it stays in place and only fades.
        let progress = GalleryPhotoZoomPolicy.dragDismissProgress(
          translation: translation.y, height: view.bounds.height)
        if reduceMotion {
          view.alpha = 1 - GalleryPhotoZoomPolicy.dragDismissFade * progress
        } else {
          view.transform = Self.dragTransform(
            translation: max(0, translation.y), progress: progress)
        }
      case .ended:
        if GalleryPhotoZoomPolicy.shouldCompleteDragDismiss(
          translation: translation, velocity: velocity)
        {
          finishFallbackDismiss(
            translation: max(0, translation.y), velocity: velocity.y, reduceMotion: reduceMotion)
        } else {
          resetFallbackTransform(animated: !reduceMotion)
        }
      case .cancelled, .failed:
        resetFallbackTransform(animated: !reduceMotion)
      default:
        break
      }
    }

    private func resetFallbackTransform(animated: Bool) {
      guard view.transform != .identity || view.alpha < 1 else { return }
      if animated {
        UIView.animate(ReadingStyle.motion) {
          self.view.transform = .identity
          self.view.alpha = 1
        }
      } else {
        view.transform = .identity
        view.alpha = 1
      }
    }

    private static func dragTransform(translation: CGFloat, progress: CGFloat)
      -> CGAffineTransform
    {
      let scale = 1 - (1 - GalleryPhotoZoomPolicy.dragDismissMinimumScale) * progress
      return CGAffineTransform(translationX: 0, y: translation).scaledBy(x: scale, y: scale)
    }

    /// A drag past the threshold carries the page on out of the screen from where the finger
    /// left it, at the finger's speed, instead of snapping back to the top and sliding down
    /// again; the presentation then ends without a second animation.
    private func finishFallbackDismiss(
      translation: CGFloat, velocity: CGFloat, reduceMotion: Bool
    ) {
      fallbackDismissPanRecognizer?.isEnabled = false
      let height = max(view.bounds.height, 1)
      let remaining = max(height - translation, 1)
      UIView.animate(
        ReadingStyle.motion(reduced: reduceMotion, velocity: Double(max(0, velocity) / remaining))
      ) {
        if reduceMotion {
          self.view.alpha = 0
        } else {
          self.view.transform = Self.dragTransform(translation: height, progress: 1)
        }
      } completion: { [weak self] in
        guard let self else { return }
        self.dismissesWithoutAnimation = true
        self.bridge.requestDismiss()
      }
    }
  }
#endif
