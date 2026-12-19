#if canImport(UIKit)
  import RoostDomain
  import UIKit

  /// Which of Home's kept timelines is showing, so Home can keep the reading position of the one
  /// it leaves (`HomeSegmentRetentionPolicy`) without SwiftUI re-evaluating on every bind.
  @MainActor
  final class HomeActiveListBridge {
    private weak var activeController: TimelineCollectionViewController?

    func bindActiveController(_ controller: TimelineCollectionViewController) {
      activeController = controller
    }

    func unbindController(_ controller: TimelineCollectionViewController) {
      guard activeController === controller else { return }
      activeController = nil
    }

    func currentActiveAnchor() -> ViewportAnchor? {
      guard let controller = activeController, let input = controller.currentInput else {
        return nil
      }
      return controller.currentViewportAnchor(for: input.renderingID)
    }
  }
#endif
