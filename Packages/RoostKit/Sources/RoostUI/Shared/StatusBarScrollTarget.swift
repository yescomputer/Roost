import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

extension View {
  /// For a scroll view that is not the page's reading, such as the account drawer or Home's
  /// timelines: a tap on the status bar scrolls the page's list instead. On iPhone the tap scrolls
  /// nothing while more than one scroll view on screen takes it, and SwiftUI has no
  /// `scrollsToTop`; put this on the scroll view's content.
  func leavesStatusBarTapToPage() -> some View {
    #if canImport(UIKit)
      background(StatusBarTapOptOut().accessibilityHidden(true))
    #else
      self
    #endif
  }
}

#if canImport(UIKit)
  /// Turns `scrollsToTop` off on the scroll view it sits in once it is in a window.
  private struct StatusBarTapOptOut: UIViewRepresentable {
    func makeUIView(context: Context) -> Probe {
      let probe = Probe()
      probe.isUserInteractionEnabled = false
      return probe
    }
    func updateUIView(_ uiView: Probe, context: Context) {}

    final class Probe: UIView {
      override func didMoveToWindow() {
        super.didMoveToWindow()
        var next = superview
        while let view = next {
          if let scroll = view as? UIScrollView {
            scroll.scrollsToTop = false
            return
          }
          next = view.superview
        }
      }
    }
  }
#endif
