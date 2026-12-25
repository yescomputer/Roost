import Foundation
import RoostDomain
import SwiftUI

#if canImport(UIKit)
  import UIKit
#endif

/// A post's translation state on its header line, after the time: "Name ✓ @handle · 2h ·
/// 〔译〕Original". It is metadata, not a link: the secondary colour with a symbol, a failure
/// with its `NoticeTone` symbol. The source ("Translated by X") is only read by VoiceOver here;
/// the focused post keeps its own line with the source and Copy translation. When the line is
/// too narrow for the name, the time and the control, the row keeps the separate translation
/// line instead (`fitsInHeader`); accessibility sizes always do.
nonisolated struct PostHeaderTranslation: Equatable {
  enum Action: Equatable { case toggle, retry, settings }

  let symbol: String
  /// The symbol takes `NoticeTone.failure`'s colour.
  let failed: Bool
  let title: String
  let accessibilityLabel: String
  let accessibilityValue: String?
  /// Nil for a state that only reads (translating, unavailable).
  let action: Action?
  /// Kept from the separate line so tests and VoiceOver find the same control.
  let identifier: String
  /// The compact header omits the source line that carries this warning.
  var needsNumberReview = false

  static let translateSymbol = "translate"

  static func resolve(
    displayState: PostTranslationState,
    failureReason: PostTranslationError?,
    shownTranslation: RoostDomain.Translation?,
    canTranslate: Bool,
    isUsingCloudTranslation: Bool,
    locale: Locale,
    quote: Bool = false
  ) -> PostHeaderTranslation? {
    let prefix = quote ? "quote" : "post"
    switch displayState {
    case .translating:
      let title = String(localized: "Translating…")
      return Self(
        symbol: translateSymbol, failed: false, title: title, accessibilityLabel: title,
        accessibilityValue: nil, action: nil, identifier: prefix + "-translation-translating")
    case .unavailable:
      let message =
        isUsingCloudTranslation
        ? String(localized: "The selected translation service isn't available.")
        : String(localized: "X translation isn't available for this post right now.")
      return Self(
        symbol: NoticeTone.failure.symbol, failed: true,
        title: String(localized: "Can't translate"), accessibilityLabel: message,
        accessibilityValue: nil, action: nil, identifier: prefix + "-translation-unavailable")
    case .failed:
      let reason = failureReason ?? .failed
      let opensSettings = reason == .unauthorized || reason == .missingAPIKey
      let title = opensSettings ? String(localized: "Settings") : String(localized: "Retry")
      return Self(
        symbol: NoticeTone.failure.symbol, failed: true, title: title,
        accessibilityLabel: title, accessibilityValue: translationErrorMessageString(reason),
        action: opensSettings ? .settings : .retry,
        identifier: prefix + (opensSettings ? "-translation-settings" : "-translation-retry"))
    case .idle, .translated:
      let toggle = quote ? "quote-translate" : "preview-translate"
      if let shownTranslation {
        let source = String(
          localized: TimelinePostView.translatedBy(shownTranslation, locale: locale))
        return Self(
          symbol: translateSymbol, failed: false,
          title: String(
            localized: "Post translation original", defaultValue: "Original",
            comment: "Shows a translated post's original text; not an image's original size."),
          accessibilityLabel: String(localized: "\(source). Show original"),
          accessibilityValue: nil, action: .toggle, identifier: toggle,
          needsNumberReview: shownTranslation.needsNumberReview == true)
      }
      guard canTranslate else { return nil }
      return Self(
        symbol: translateSymbol, failed: false, title: String(localized: "Translate"),
        accessibilityLabel: String(localized: "Show translation"), accessibilityValue: nil,
        action: .toggle, identifier: toggle)
    }
  }

  static func resolve(_ snapshot: PostTranslationSnapshot, locale: Locale)
    -> PostHeaderTranslation?
  {
    guard snapshot.hasTranslationControls else { return nil }
    return resolve(
      displayState: snapshot.displayState, failureReason: snapshot.failureReason,
      shownTranslation: snapshot.shownTranslation, canTranslate: snapshot.canTranslate,
      isUsingCloudTranslation: snapshot.isUsingCloudTranslation, locale: locale)
  }

  static func resolve(_ snapshot: QuoteTranslationSnapshot, locale: Locale)
    -> PostHeaderTranslation?
  {
    guard snapshot.hasTranslationControls else { return nil }
    return resolve(
      displayState: snapshot.displayState, failureReason: snapshot.failureReason,
      shownTranslation: snapshot.shownTranslation, canTranslate: snapshot.canTranslate,
      isUsingCloudTranslation: snapshot.isUsingCloudTranslation, locale: locale, quote: true)
  }

  /// The symbol sits in a box of one width whatever it is, so every layout measures it alike. It
  /// is set a little smaller than the text, so it reads as a mark beside the word.
  static func symbolBox(size: CGFloat) -> CGFloat { ceil(size * 1.3) }
  static func symbolSize(_ size: CGFloat) -> CGFloat { (size * 0.85).rounded() }
  static let symbolGap: CGFloat = 2

  /// The control's width at the header's metadata size.
  func width(size: CGFloat) -> CGFloat {
    Self.symbolBox(size: size) + Self.symbolGap
      + PostRowFontMetrics.singleLineWidth(title, size: size)
  }

  /// Whether the name, the time and this control share the header line: the name keeps at least
  /// about two and a half characters and the time a short date's room, so a relative time that
  /// grows ("59m" → "1h") never moves the control to a line of its own. Only the title decides
  /// beyond the width and text sizes, and a title changes only with the text it stands for.
  func fitsInHeader(
    lineWidth: CGFloat, showsMenu: Bool, typography: ReadingTypography,
    accessibilitySize: Bool = false
  ) -> Bool {
    guard !accessibilitySize, !needsNumberReview else { return false }
    let gap = PostRowMetrics.headerNameBadgeSpacing
    let usable =
      lineWidth - PostRowMetrics.headerMenuTrailingReservation(showsHeaderMenu: showsMenu)
    let name = typography.nameSize * 2.5
    let time = typography.metadataSize * 5
    return name + gap + time + gap + width(size: typography.metadataSize) <= usable
  }
}

/// The header's translation control in SwiftUI, after `PostTimeSuffix`. Its 44 pt target hangs
/// over the line instead of setting its height (`overhangingTarget()`).
struct PostHeaderTranslationControl: View {
  let translation: PostHeaderTranslation
  let perform: (PostHeaderTranslation.Action) -> Void
  @Environment(\.readingDisplay.typography) private var typography

  var body: some View {
    let size = typography.metadataSize
    HStack(alignment: .firstTextBaseline, spacing: PostRowMetrics.headerNameBadgeSpacing) {
      Text(verbatim: "·").accessibilityHidden(true)
      if let action = translation.action {
        Button {
          perform(action)
        } label: {
          label(size: size).overhangingTarget()
        }
        .buttonStyle(.plain)
      } else {
        label(size: size)
      }
    }
    .font(typography.metadata).foregroundStyle(.secondary)
    .lineLimit(1).fixedSize()
  }

  private func label(size: CGFloat) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: PostHeaderTranslation.symbolGap) {
      Image(systemName: translation.symbol)
        .font(.system(size: PostHeaderTranslation.symbolSize(size)))
        .foregroundStyle(
          translation.failed ? AnyShapeStyle(NoticeTone.failure.color) : AnyShapeStyle(.secondary)
        )
        .frame(width: PostHeaderTranslation.symbolBox(size: size))
      Text(verbatim: translation.title)
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Text(verbatim: translation.accessibilityLabel))
    .accessibilityValue(Text(verbatim: translation.accessibilityValue ?? ""))
    .accessibilityIdentifier(translation.identifier)
  }
}

#if canImport(UIKit)
  /// The UIKit twin of `PostHeaderTranslationControl`, placed by `NativePostHeaderView` after the
  /// time. Its bounds are the line's height; taps reach 44 pt around it (`hitFrame`).
  @MainActor final class NativeHeaderTranslationControl: ReadingPressControl {
    private let dotLabel = UILabel()
    private let symbolView = UIImageView()
    private let titleLabel = UILabel()
    private(set) var translation: PostHeaderTranslation?
    private var size: CGFloat = ReadingTypography().metadataSize
    var onAction: ((PostHeaderTranslation.Action) -> Void)?

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .clear
      isAccessibilityElement = true
      for label in [dotLabel, titleLabel] {
        label.textColor = .secondaryLabel
        label.numberOfLines = 1
        label.isUserInteractionEnabled = false
        addSubview(label)
      }
      dotLabel.text = "·"
      dotLabel.isAccessibilityElement = false
      symbolView.contentMode = .center
      symbolView.isUserInteractionEnabled = false
      addSubview(symbolView)
      addTarget(self, action: #selector(press), for: .touchUpInside)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    func configure(_ translation: PostHeaderTranslation, size: CGFloat) {
      let changed = self.translation != translation || self.size != size
      self.translation = translation
      self.size = size
      guard changed else { return }
      let font = UIFont.systemFont(ofSize: size)
      dotLabel.font = font
      titleLabel.font = font
      titleLabel.text = translation.title
      symbolView.image = UIImage(
        systemName: translation.symbol,
        withConfiguration: UIImage.SymbolConfiguration(
          font: .systemFont(ofSize: PostHeaderTranslation.symbolSize(size))))
      symbolView.tintColor =
        translation.failed ? UIColor(NoticeTone.failure.color) : .secondaryLabel
      accessibilityLabel = translation.accessibilityLabel
      accessibilityValue = translation.accessibilityValue
      accessibilityIdentifier = translation.identifier
      accessibilityTraits = translation.action != nil ? .button : .staticText
      isEnabled = translation.action != nil
      setNeedsLayout()
    }

    /// " · 〔译〕Original" from the gap after the time to the title's end.
    var contentWidth: CGFloat {
      guard let translation else { return 0 }
      return PostRowMetrics.headerNameBadgeSpacing + dotWidth
        + PostRowMetrics.headerNameBadgeSpacing + translation.width(size: size)
    }
    private var dotWidth: CGFloat { PostRowFontMetrics.singleLineWidth("·", size: size) }

    /// Lays the parts out on a line of `height` whose text baseline is at `baseline`.
    func layoutParts(height: CGFloat, baseline: CGFloat, isRTL: Bool) {
      let font = UIFont.systemFont(ofSize: size)
      let lineH = ceil(font.lineHeight)
      let textY = baseline - font.ascender
      let width = bounds.width
      var x = PostRowMetrics.headerNameBadgeSpacing
      func place(_ view: UIView, _ w: CGFloat, y: CGFloat, h: CGFloat) {
        view.frame = PostRowMetrics.mirroredRect(
          leadingX: x, y: y, width: w, height: h, containerWidth: width, isRTL: isRTL)
        x += w
      }
      place(dotLabel, dotWidth, y: textY, h: lineH)
      x += PostRowMetrics.headerNameBadgeSpacing
      let box = PostHeaderTranslation.symbolBox(size: size)
      // The symbol's own baseline on the text's, as `Text` beside an `Image` sets them.
      let symbolH = symbolView.image?.size.height ?? lineH
      let symbolBaseline = symbolView.image?.baselineOffsetFromBottom ?? 0
      place(symbolView, box, y: baseline - symbolH + symbolBaseline, h: symbolH)
      x += PostHeaderTranslation.symbolGap
      place(
        titleLabel, PostRowFontMetrics.singleLineWidth(translation?.title ?? "", size: size),
        y: textY, h: lineH)
    }

    /// Taps reach 44 pt tall around the line and from the dot to the title's end.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
      guard isEnabled else { return false }
      let extra = max(0, (ReadingStyle.minimumTap - bounds.height) / 2)
      return bounds.insetBy(dx: 0, dy: -extra).contains(point)
    }

    @objc private func press() {
      guard let action = translation?.action else { return }
      onAction?(action)
    }

    func prepareForReuse() {
      translation = nil
      onAction = nil
      titleLabel.text = nil
      symbolView.image = nil
    }
  }
#endif
