#if canImport(UIKit)
  import UIKit

  /// The UIKit twin of `floatingGlass(in: Capsule(), style: .overMedia)` for controls laid over
  /// media in timeline cells (play, ALT, retry): clear glass over the same dim, light on dark. It
  /// sits inside the control as its backdrop, so hiding or reusing the control takes it along, and
  /// like the SwiftUI rows' controls its glass stays still while pressed.
  @MainActor final class OverMediaGlassBackdrop: UIView {
    private let dim = UIView()
    private let glass = UIVisualEffectView(effect: UIGlassEffect(style: .clear))

    override init(frame: CGRect) {
      super.init(frame: frame)
      isUserInteractionEnabled = false
      isAccessibilityElement = false
      overrideUserInterfaceStyle = .dark
      dim.backgroundColor = UIColor.black.withAlphaComponent(FloatingGlass.overMediaDim)
      dim.cornerConfiguration = .capsule()
      glass.cornerConfiguration = .capsule()
      addSubview(dim)
      addSubview(glass)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
      super.layoutSubviews()
      dim.frame = bounds
      glass.frame = bounds
    }
  }
#endif
