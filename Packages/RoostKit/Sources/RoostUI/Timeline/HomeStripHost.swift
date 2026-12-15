#if canImport(UIKit)
  import CoreGraphics
  import Foundation
  import RoostDomain
  import SwiftUI
  import UIKit

  @MainActor
  protocol HomeStripScrollViewHosting: AnyObject {
    func setScrollView(_ scrollView: UIScrollView?)
  }

  /// Coordinates the Home feed strip's `UIScrollEdgeElementContainerInteraction` and measured
  /// height with whichever segment's `TimelineCollectionViewController` is currently active,
  /// without forcing SwiftUI body re-evaluations on controller binding changes.
  @MainActor
  final class HomeStripBridge {
    private weak var stripHost: (any HomeStripScrollViewHosting)?
    private weak var activeController: TimelineCollectionViewController?
    private(set) var stripHeight: CGFloat = 0

    func attachStripHost(_ host: any HomeStripScrollViewHosting) {
      stripHost = host
      host.setScrollView(activeController?.collectionView)
    }

    func detachStripHost(_ host: any HomeStripScrollViewHosting) {
      if stripHost === host {
        stripHost = nil
      }
    }

    func bindActiveController(_ controller: TimelineCollectionViewController) {
      activeController = controller
      stripHost?.setScrollView(controller.collectionView)
      if stripHeight > 0.5 {
        controller.applyExtraTopInsetHeight(stripHeight)
      }
    }

    func unbindController(_ controller: TimelineCollectionViewController) {
      guard activeController === controller else { return }
      activeController = nil
      stripHost?.setScrollView(nil)
    }

    func updateStripHeight(_ height: CGFloat) {
      let sanitized = HomeScrollControllerMetrics.sanitizedInsetHeight(height)
      guard abs(sanitized - stripHeight) > 0.5 else { return }
      stripHeight = sanitized
      activeController?.applyExtraTopInsetHeight(sanitized)
    }

    func currentActiveAnchor() -> ViewportAnchor? {
      guard let controller = activeController, let input = controller.currentInput else {
        return nil
      }
      return controller.currentViewportAnchor(for: input.renderingID)
    }
  }

  /// UIKit container controller hosting the SwiftUI Home feed strip and attaching
  /// `UIScrollEdgeElementContainerInteraction` so UIKit's hard top scroll edge accounts for the
  /// strip's glass capsules, menu, and add button above the active `UICollectionView`.
  @MainActor
  final class HomeStripHostController<Content: View>: UIViewController, HomeStripScrollViewHosting {
    private let hostingController: UIHostingController<Content>
    let edgeInteraction = UIScrollEdgeElementContainerInteraction()
    weak var bridge: HomeStripBridge?
    private var lastReportedHeight: CGFloat = 0

    init(rootView: Content, bridge: HomeStripBridge) {
      self.hostingController = UIHostingController(rootView: rootView)
      self.bridge = bridge
      super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    isolated deinit {
      bridge?.detachStripHost(self)
    }

    override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = .clear
      view.clipsToBounds = false

      hostingController.view.backgroundColor = .clear
      hostingController.view.clipsToBounds = false
      hostingController.safeAreaRegions = []
      addChild(hostingController)
      hostingController.view.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(hostingController.view)
      NSLayoutConstraint.activate([
        hostingController.view.topAnchor.constraint(equalTo: view.topAnchor),
        hostingController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
        hostingController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        hostingController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      ])
      hostingController.didMove(toParent: self)

      edgeInteraction.edge = .top
      view.addInteraction(edgeInteraction)
      bridge?.attachStripHost(self)
    }

    func update(rootView: Content, bridge: HomeStripBridge) {
      if self.bridge !== bridge {
        self.bridge?.detachStripHost(self)
        self.bridge = bridge
        bridge.attachStripHost(self)
      }
      hostingController.rootView = rootView
    }

    func setScrollView(_ scrollView: UIScrollView?) {
      if edgeInteraction.scrollView !== scrollView {
        edgeInteraction.scrollView = scrollView
      }
      if edgeInteraction.edge != .top {
        edgeInteraction.edge = .top
      }
    }

    func measuredHeight(forWidth width: CGFloat) -> CGFloat {
      let targetWidth = width.isFinite && width > 0 ? width : max(1, view.bounds.width)
      let fitted = hostingController.sizeThatFits(
        in: CGSize(width: targetWidth, height: .greatestFiniteMagnitude))
      guard fitted.height.isFinite, fitted.height > 0 else { return 44 }
      return ceil(max(44, fitted.height))
    }

    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      let height = view.bounds.height
      if height.isFinite, height > 0.5, abs(height - lastReportedHeight) > 0.5 {
        lastReportedHeight = height
        bridge?.updateStripHeight(height)
      }
    }

    func tearDown() {
      bridge?.detachStripHost(self)
      edgeInteraction.scrollView = nil
      bridge = nil
    }
  }

  struct HomeStripHostedRootView<Content: View>: View {
    let readingDisplay: ReadingDisplayScope
    let readingServices: ReadingServicesScope
    let content: Content

    var body: some View {
      content
        .environment(\.readingDisplay, readingDisplay)
        .environment(\.readingServices, readingServices)
        .tint(readingDisplay.accent)
    }
  }

  struct HomeStripHostRepresentable<Content: View>: UIViewControllerRepresentable {
    let bridge: HomeStripBridge
    let content: Content

    func makeUIViewController(context: Context)
      -> HomeStripHostController<HomeStripHostedRootView<Content>>
    {
      HomeStripHostController(
        rootView: HomeStripHostedRootView(
          readingDisplay: context.environment.readingDisplay,
          readingServices: context.environment.readingServices,
          content: content),
        bridge: bridge)
    }

    func updateUIViewController(
      _ controller: HomeStripHostController<HomeStripHostedRootView<Content>>,
      context: Context
    ) {
      controller.update(
        rootView: HomeStripHostedRootView(
          readingDisplay: context.environment.readingDisplay,
          readingServices: context.environment.readingServices,
          content: content),
        bridge: bridge)
    }

    func sizeThatFits(
      _ proposal: ProposedViewSize,
      uiViewController: HomeStripHostController<HomeStripHostedRootView<Content>>,
      context: Context
    ) -> CGSize? {
      let width = proposal.width ?? uiViewController.view.bounds.width
      let height = uiViewController.measuredHeight(forWidth: width)
      return CGSize(width: width > 0 ? width : UIView.noIntrinsicMetric, height: height)
    }

    static func dismantleUIViewController(
      _ controller: HomeStripHostController<HomeStripHostedRootView<Content>>,
      coordinator: ()
    ) {
      controller.tearDown()
    }
  }
#endif
