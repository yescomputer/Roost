#if canImport(UIKit)
  package import SwiftUI
  package import UIKit

  extension UIView {
    /// Crossfades what this view draws now into what it draws after the changes made in this
    /// turn, over `ReadingStyle.fade`; Reduce Motion keeps it, as it keeps every fade. Its frame
    /// still changes at once.
    func crossfadeNextDraw() {
      let transition = CATransition()
      transition.type = .fade
      transition.duration = ReadingStyle.fadeDuration
      transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      layer.add(transition, forKey: "reading.crossfade")
    }
  }

  /// A change that redraws the whole window at once (the appearance, the accent, another
  /// account's shell) crossfades from the window as it was into the new one over
  /// `ReadingStyle.fade`, as the system's own appearance switch does, instead of cutting.
  /// Put it in the background of the root that changes; the first value only records itself.
  package struct WindowCrossfade<Trigger: Equatable>: UIViewRepresentable {
    let trigger: Trigger
    package init(trigger: Trigger) { self.trigger = trigger }
    package func makeUIView(context: Context) -> Marker { Marker(trigger: trigger) }
    package func updateUIView(_ marker: Marker, context: Context) {
      guard marker.trigger != trigger else { return }
      marker.trigger = trigger
      marker.window?.crossfadeNextDraw()
    }
    package final class Marker: UIView {
      var trigger: Trigger
      init(trigger: Trigger) {
        self.trigger = trigger
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
      }
      required init?(coder: NSCoder) { nil }
    }
  }

  extension UIImageView {
    /// Shows a picture that has loaded. One that came over the network into an empty view fades
    /// in (`crossfadeNextDraw`, kept under Reduce Motion); one from a cache, or a sharper one
    /// replacing a preview, is simply there, as `RemoteImage` does in SwiftUI.
    func showLoaded(_ image: UIImage, fromNetwork: Bool) {
      if fromNetwork, self.image == nil { crossfadeNextDraw() }
      self.image = image
    }
  }

  /// What a press looks like on UIKit content that opens something: a row takes the
  /// quaternary fill, a card or an avatar dims. Both show at once on touch down and go with
  /// `ReadingStyle.fade` on release, as the hosted rows' plain buttons do.
  @MainActor enum ReadingPress {
    static let dimmedAlpha: CGFloat = 0.6

    static func dim(_ view: UIView, pressed: Bool) {
      if pressed {
        view.alpha = dimmedAlpha
      } else if view.alpha != 1 {
        UIView.animate(ReadingStyle.fade) { view.alpha = 1 }
      }
    }

    static func fill(_ view: UIView, pressed: Bool) {
      if pressed {
        view.backgroundColor = .quaternarySystemFill
      } else {
        UIView.animate(ReadingStyle.fade) { view.backgroundColor = .clear }
      }
    }
  }

  /// A control that opens something (an avatar, an author, a social-context line): dims while
  /// pressed, as `ReadingPress.dim`.
  class ReadingPressControl: UIControl {
    override var isHighlighted: Bool {
      didSet {
        guard isHighlighted != oldValue else { return }
        ReadingPress.dim(self, pressed: isHighlighted)
      }
    }
  }
#endif
