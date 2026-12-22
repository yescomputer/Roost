import Foundation
package import RoostDomain
import RoostIdentity
import RoostMedia
package import SwiftUI

/// Row dates share one year boundary; exact contexts retain their clock time.
nonisolated enum ReadingDateFormat: Equatable, Sendable {
  case relative, monthDay, fullDate
  static let relativeWindow: TimeInterval = 7 * 86_400
  static func style(for date: Date, now: Date, calendar: Calendar = .current) -> Self {
    guard calendar.isDate(date, equalTo: now, toGranularity: .year) else { return .fullDate }
    return now.timeIntervalSince(date) < relativeWindow ? .relative : .monthDay
  }
  static func absolute(
    _ date: Date, now: Date = .now, includesTime: Bool = false, alwaysYear: Bool = true,
    locale: Locale = .current, calendar: Calendar = .current
  ) -> String {
    var format = Date.FormatStyle().month(.abbreviated).day()
    if alwaysYear || !calendar.isDate(date, equalTo: now, toGranularity: .year) {
      format = format.year()
    }
    if includesTime { format = format.hour().minute() }
    format.locale = locale
    format.calendar = calendar
    format.timeZone = calendar.timeZone
    return date.formatted(format)
  }
  /// A focused post's time, then its date in digits, as X's post page shows them.
  static func timeAndDate(_ date: Date, locale: Locale = .current, calendar: Calendar = .current)
    -> String
  {
    var time = Date.FormatStyle().hour().minute()
    var day = Date.FormatStyle().year().month(.defaultDigits).day()
    time.locale = locale
    time.calendar = calendar
    time.timeZone = calendar.timeZone
    day.locale = locale
    day.calendar = calendar
    day.timeZone = calendar.timeZone
    return "\(date.formatted(time)) · \(date.formatted(day))"
  }
  static func narrowRelative(_ date: Date, locale: Locale) -> NarrowRelativeDateStyle {
    NarrowRelativeDateStyle(date, locale: locale)
  }
  static func monthAndYear(_ date: Date, locale: Locale = .current) -> String {
    date.formatted(.dateTime.month(.wide).year().locale(locale))
  }
  /// A birthday is a Gregorian civil date, not an instant in the device's time zone.
  static func birthday(year: Int64, month: Int64, day: Int64, locale: Locale = .current) -> String?
  {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let parts = DateComponents(year: Int(year), month: Int(month), day: Int(day))
    guard let date = calendar.date(from: parts),
      calendar.dateComponents([.year, .month, .day], from: date) == parts
    else { return nil }
    return absolute(date, locale: locale, calendar: calendar)
  }
}

/// A focused post's time and date, in the viewer's calendar and time zone.
struct ReadingTimeAndDate: View {
  let date: Date
  @Environment(\.locale) private var locale
  @Environment(\.calendar) private var calendar
  @Environment(\.timeZone) private var timeZone
  var body: some View {
    var shownCalendar = calendar
    shownCalendar.timeZone = timeZone
    return Text(
      verbatim: ReadingDateFormat.timeAndDate(date, locale: locale, calendar: shownCalendar))
  }
}

struct ReadingDate: View {
  let date: Date
  var exact = false
  var includesTime = false
  @Environment(\.locale) private var locale
  @Environment(\.calendar) private var calendar
  @Environment(\.timeZone) private var timeZone
  var body: some View {
    Self.text(
      date, exact: exact, includesTime: includesTime, locale: locale, calendar: calendar,
      timeZone: timeZone)
  }

  /// The date as `Text`, so it can end a line of other text.
  static func text(
    _ date: Date, exact: Bool = false, includesTime: Bool = false, locale: Locale,
    calendar: Calendar, timeZone: TimeZone
  ) -> Text {
    let now = Date.now
    var shownCalendar = calendar
    shownCalendar.timeZone = timeZone
    if !exact, ReadingDateFormat.style(for: date, now: now, calendar: shownCalendar) == .relative {
      // Narrow units ("5m ago", "5 分钟前") leave the name its room; the text keeps updating.
      return Text(
        .currentDate, format: ReadingDateFormat.narrowRelative(min(date, now), locale: locale))
    }
    return Text(
      verbatim: ReadingDateFormat.absolute(
        date, now: now, includesTime: includesTime, alwaysYear: exact,
        locale: locale, calendar: shownCalendar))
  }
}

/// A line of text that ends with its time, " · 2h", as X's rows end theirs.
struct DatedText: View {
  let text: AttributedString
  let date: Date?
  let font: Font
  @Environment(\.locale) private var locale
  @Environment(\.calendar) private var calendar
  @Environment(\.timeZone) private var timeZone
  var body: some View {
    let message = Text(text).font(font)
    if let date {
      let time = ReadingDate.text(date, locale: locale, calendar: calendar, timeZone: timeZone)
        .font(ReadingStyle.metadata).foregroundStyle(.secondary)
      let dot = Self.separator.font(ReadingStyle.metadata).foregroundStyle(.secondary)
      Text("\(message)\(dot)\(time)")
    } else {
      message
    }
  }

  /// " · " between a message and its time. No-break spaces keep the time with the message's last
  /// word, so a wrapped line never starts with the dot.
  static var separator: Text { Text(verbatim: "\u{00A0}·\u{00A0}") }
}

/// Shared reading geometry. Visible marks stay compact; actions keep at least 44 pt bounds.
package enum ReadingStyle {
  nonisolated package static let pageInset: CGFloat = 20
  nonisolated package static let columnSpacing: CGFloat = 8
  nonisolated package static let componentSpacing: CGFloat = 6
  nonisolated package static let rowTop: CGFloat = 12
  nonisolated package static let rowBottom: CGFloat = 6
  nonisolated package static let avatar: CGFloat = 40
  nonisolated package static let profileAvatar: CGFloat = 80
  /// An account picture beside a control rather than a row: the bar's own account, a switcher.
  nonisolated package static let smallAvatar: CGFloat = 32
  /// The smallest square any control answers taps across, whatever its visible size.
  nonisolated package static let minimumTap: CGFloat = 44
  /// Gaps beyond the row's own spacing: between two lines of one item (a title over its
  /// subtitle), between an icon or badge and its text, and between separate groups (a state's
  /// message and its action). Everything else uses the row tokens above.
  nonisolated package static let lineGap: CGFloat = 2
  nonisolated package static let inlineGap: CGFloat = 4
  nonisolated package static let groupGap: CGFloat = 16
  /// Corner sizes, smallest to largest: badges laid over media, standalone controls, media,
  /// cards, and panels floating over the content (bottom notices). Something nested inside a
  /// card, such as a poll choice or a card's thumbnail, takes `concentric()` instead, so the two
  /// curves stay concentric. Cards and media keep their `hairline` in every appearance.
  nonisolated package static let badgeRadius: CGFloat = 6
  nonisolated package static let controlRadius: CGFloat = 10
  nonisolated package static let mediaRadius: CGFloat = 12
  nonisolated package static let cardRadius: CGFloat = 16
  nonisolated package static let floatingRadius: CGFloat = 20
  /// The hairline is one pixel of the separator colour at this opacity, in SwiftUI
  /// (`hairline(in:)`) and UIKit (`CALayer.applyHairline`) alike.
  nonisolated package static let hairlineOpacity: CGFloat = 0.7
  /// The padding `readingCard()` puts between a card's edge and its content.
  nonisolated package static let cardInset: CGFloat = 12
  /// A corner inside another, `inset` from its edge: the outer radius less the inset, and never
  /// tighter than a badge's.
  nonisolated package static func concentric(
    in outer: CGFloat = cardRadius, inset: CGFloat = cardInset
  )
    -> CGFloat
  {
    max(badgeRadius, outer - inset)
  }
  nonisolated package static let mediaMaximumHeight: CGFloat = 450
  nonisolated package static let readingWidth: CGFloat = 680
  /// What stands in for an image, a card's cover or an avatar that has not loaded: the system's
  /// quaternary fill (UIKit `.quaternarySystemFill`), with a `photo` symbol at
  /// `placeholderSymbolStyle` in the secondary colour where media failed or has no preview.
  package static var placeholderFill: some ShapeStyle { .fill.quaternary }
  nonisolated static let placeholderSymbolStyle = Font.TextStyle.title2
  /// The verified badge is the system blue whatever the accent, as on X: it says who an account
  /// is, not that something can be tapped. UIKit cells draw `.systemBlue`.
  package static let verifiedBadge = Color.blue
  package static let name = Font.subheadline.weight(.semibold)
  package static let metadata = Font.footnote
  /// The app's two motions, in SwiftUI and in UIKit alike (`UIView.animate(ReadingStyle.motion)`,
  /// never a bare duration or spring; D34 ②). `motion` moves, resizes or swaps something: a
  /// snappy spring that settles with the slight bounce (0.15) of the system's own controls.
  /// `fade` only changes opacity. Under Reduce Motion a move becomes a fade
  /// (`motion(reduced:)`), and a fade stays a fade: it is never switched off.
  package static let motion = Animation.snappy(duration: 0.25)
  package static let fade = Animation.easeInOut(duration: fadeDuration)
  /// `fade`'s length, for Core Animation transitions, which take a duration rather than an
  /// `Animation` (`UIView.crossfadeNextDraw()`).
  nonisolated static let fadeDuration: TimeInterval = 0.2
  /// `motion`, or `fade` under Reduce Motion.
  package static func motion(reduced: Bool) -> Animation { reduced ? fade : motion }
  /// `motion` carrying on from a finger that let go (a drawer flicked open or shut): the same
  /// spring, starting at `velocity`, the finger's speed as a fraction of the distance left per
  /// second, so a quick flick is not caught and slowed. `fade` under Reduce Motion.
  package static func motion(reduced: Bool, velocity: Double) -> Animation {
    reduced ? fade : .interpolatingSpring(.snappy(duration: 0.25), initialVelocity: velocity)
  }
  /// A scroll the app makes (to a chosen tab of a strip, to a field that gained focus): `motion`,
  /// or none under Reduce Motion, where the content is simply there; a fade cannot stand in for
  /// a scroll. UIKit scrolls the same way (`setContentOffset(_:animated: !reduceMotion)`).
  package static func scroll(reduced: Bool) -> Animation? { reduced ? nil : motion }
  /// Only for what a finger does to a control while it is down, such as an action's symbol
  /// shrinking a little: quicker than `motion`, so the press keeps up with the finger. Reduce
  /// Motion leaves the press out.
  package static let press = Animation.easeOut(duration: 0.1)
  /// Something the person adds to or removes from what they are writing (an attachment, a poll
  /// choice): it grows from `insertionScale` as it fades in, with `motion`; under Reduce Motion
  /// it only fades.
  package static func insertion(reduced: Bool, anchor: UnitPoint = .center) -> AnyTransition {
    // SwiftUI exempts `AnyTransition.opacity` from isolation checking; it is immutable.
    unsafe reduced
      ? .opacity : .scale(scale: insertionScale, anchor: anchor).combined(with: .opacity)
  }
  nonisolated static let insertionScale: CGFloat = 0.94
  /// Floating glass that arrives or leaves on its own (a bottom notice card, the new-posts
  /// capsule): the glass materializes, as the system's glass does (`glassEffectTransition`
  /// `.materialize`, the default for glass outside a `FloatingGlassGroup`), so the view adds no
  /// fade of its own: a fade over glass shows the posts behind through the card's words. It
  /// slides in from `edge` with the transaction's `motion`; under Reduce Motion it only
  /// materializes. Not for `.overMedia` glass, whose dim is not glass and would cut in.
  package static func glassArrival(from edge: Edge, reduced: Bool) -> AnyTransition {
    reduced ? .identity : .move(edge: edge)
  }
  /// How long a load may take before anything says it is loading: a spinner, a skeleton or a
  /// "Saving…" subtitle then fades in (`fade`), so a quick load or save never flashes one. The
  /// launch page and the gallery's buffering spinner wait twice as long, since a cached launch
  /// or a brief stall in a video is common.
  package static let loadingDelay: Duration = .milliseconds(200)
  /// How long before a load that is still going on says so in words.
  package static let slowLoadingDelay: Duration = .seconds(5)
}

/// A symbol beside short text in a post row (a warning, an unavailable post, a disclosure): the
/// symbol on the text's baseline, `inlineGap` before the text. UIKit labels draw the same with
/// `NSAttributedString.readingLabel`.
struct ReadingInlineLabelStyle: LabelStyle {
  func makeBody(configuration: Configuration) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: ReadingStyle.inlineGap) {
      configuration.icon
      configuration.title
    }
  }
}

extension LabelStyle where Self == ReadingInlineLabelStyle {
  static var readingInline: ReadingInlineLabelStyle { ReadingInlineLabelStyle() }
}

#if canImport(UIKit)
  extension NSAttributedString {
    /// The UIKit twin of `.labelStyle(.readingInline)`: the symbol at the text's font, then
    /// `inlineGap` (an empty attachment of that width, not a space), then the text.
    static func readingLabel(symbol: String, text: String, font: UIFont, color: UIColor)
      -> NSAttributedString
    {
      let attachment = NSTextAttachment()
      attachment.image = PostMenuUIKitBuilder.symbolImage(symbol)?
        .withConfiguration(UIImage.SymbolConfiguration(font: font))
        .withTintColor(color, renderingMode: .alwaysOriginal)
      let gap = NSTextAttachment()
      gap.bounds = CGRect(x: 0, y: 0, width: ReadingStyle.inlineGap, height: 0)
      let label = NSMutableAttributedString(attachment: attachment)
      label.append(NSAttributedString(attachment: gap))
      label.append(
        NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
      return label
    }
  }

  extension UIColor {
    /// The hairline's colour for these traits: the separator with its own alpha scaled by
    /// `hairlineOpacity`, as SwiftUI's `.separator.opacity(_:)` draws it.
    static func hairline(_ traits: UITraitCollection) -> CGColor {
      let separator = UIColor.separator.resolvedColor(with: traits)
      return separator.withAlphaComponent(separator.cgColor.alpha * ReadingStyle.hairlineOpacity)
        .cgColor
    }
  }

  extension CALayer {
    /// The UIKit twin of `hairline(in:)`: a pixel-wide border inside the layer's own corner.
    /// Call it again when the trait collection's appearance or display scale changes.
    func applyHairline(_ traits: UITraitCollection) {
      borderWidth = 1 / max(1, traits.displayScale)
      borderColor = UIColor.hairline(traits)
    }
  }
#endif

/// A badge laid over media, such as a video's length, "1/4", "+2" or ALT: caption digits of one
/// width in a dark capsule, inset from the media's corner. UIKit cells draw the same numbers.
package nonisolated enum MediaBadgeMetrics {
  static let horizontalPadding: CGFloat = 8
  static let verticalPadding: CGFloat = 4
  /// A round badge around a single symbol (a play mark, a check), as tall as a text badge.
  static let symbolPadding: CGFloat = 6
  /// How far a badge sits in from the media's edges.
  static let inset: CGFloat = 8
  /// A badge around one line of text of this size.
  static func badgeSize(text: CGSize) -> CGSize {
    CGSize(
      width: ceil(text.width) + 2 * horizontalPadding,
      height: ceil(text.height) + 2 * verticalPadding)
  }
  #if canImport(UIKit)
    /// The badge text for UIKit cells: caption 1, semibold, digits of one width. Labels set
    /// `adjustsFontForContentSizeCategory` so it follows Dynamic Type as the SwiftUI badge does.
    static var font: UIFont {
      UIFontMetrics(forTextStyle: .caption1).scaledFont(
        for: .monospacedDigitSystemFont(ofSize: 12, weight: .semibold))
    }
  #endif
}

/// Post text sizes from one Dynamic Type source times the in-app text size. The author's name
/// and the metadata keep their proportion to the text, so the hierarchy holds at every step.
package nonisolated struct ReadingTypography: Equatable, Sendable {
  var bodySize: CGFloat = 17
  var nameSize: CGFloat = 15
  var metadataSize: CGFloat = 13
  /// The caption step below metadata: a pinned or reposted line, badges and small labels beside
  /// post text. Metadata itself is the footnote step.
  var captionSize: CGFloat = 12
  /// A focused post reads a step larger, as the title 3 style did beside body text.
  var detailSize: CGFloat { (bodySize * 20 / 17).rounded() }
  var body: Font { .system(size: bodySize) }
  var detail: Font { .system(size: detailSize) }
  var name: Font { .system(size: nameSize, weight: .semibold) }
  /// Quoted text and card summaries share the name's size.
  var secondary: Font { .system(size: nameSize) }
  var metadata: Font { .system(size: metadataSize) }
  var caption: Font { .system(size: captionSize) }
  package init() {}
  package init(
    textSize: ReadingTextSize, body: CGFloat, name: CGFloat, metadata: CGFloat, caption: CGFloat
  ) {
    let scale = CGFloat(textSize.scale)
    bodySize = (body * scale).rounded()
    nameSize = (name * scale).rounded()
    metadataSize = (metadata * scale).rounded()
    captionSize = (caption * scale).rounded()
  }
}

private struct ReadingTypographyModifier: ViewModifier {
  let textSize: ReadingTextSize
  @ScaledMetric(relativeTo: .body) private var bodyBase: CGFloat = 17
  @ScaledMetric(relativeTo: .subheadline) private var nameBase: CGFloat = 15
  @ScaledMetric(relativeTo: .footnote) private var metadataBase: CGFloat = 13
  @ScaledMetric(relativeTo: .caption) private var captionBase: CGFloat = 12
  func body(content: Content) -> some View {
    content.transformEnvironment(\.readingDisplay) {
      $0.typography = ReadingTypography(
        textSize: textSize, body: bodyBase, name: nameBase, metadata: metadataBase,
        caption: captionBase)
    }
  }
}

/// Line spacing for reading text from the chosen line height and the text's script.
private struct ReadingLineSpacing: ViewModifier {
  let cjk: Bool
  let size: CGFloat?
  let article: Bool
  @Environment(\.readingDisplay.lineHeight) private var lineHeight
  @Environment(\.readingDisplay.typography) private var typography
  func body(content: Content) -> some View {
    content.lineSpacing(
      CGFloat(
        lineHeight.spacing(
          size: Double(size ?? typography.bodySize), cjk: cjk, article: article)))
  }
}

/// Comfortable preserves the existing spacing. Text size and tap targets remain independent.
nonisolated struct ReadingLayout: Equatable {
  let density: ReadingDensity
  init(_ density: ReadingDensity) { self.density = density }
  var rowTop: CGFloat {
    switch density {
    case .compact: 6
    case .comfortable: 12
    case .spacious: 20
    }
  }
  var rowBottom: CGFloat {
    switch density {
    case .compact: 4
    case .comfortable: 6
    case .spacious: 14
    }
  }
  var componentSpacing: CGFloat {
    switch density {
    case .compact: 4
    case .comfortable: 6
    case .spacious: 10
    }
  }
  var columnSpacing: CGFloat {
    switch density {
    case .compact: 6
    case .comfortable: 8
    case .spacious: 12
    }
  }
  var moduleSpacing: CGFloat {
    switch density {
    case .compact: 8
    case .comfortable: 12
    case .spacious: 20
    }
  }
}

nonisolated struct PostBodyLayout {
  let collapse: Bool
  let lines: Int
  let expanded: Bool
  let history: Bool
  let accessibility: Bool
  var canCollapse: Bool { collapse && !expanded && !history && !accessibility }
  func lineLimit(revealed: Bool) -> Int? { canCollapse && !revealed ? lines : nil }
}

/// A quoted card caps long text independently from the outer post's body limit. At accessibility
/// text sizes the full quoted text renders without truncation, so no collapse control is needed.
nonisolated struct QuoteBodyLayout: Equatable {
  static let defaultLineLimit = 4
  let previewOnly: Bool
  let history: Bool
  let accessibility: Bool
  var canCollapse: Bool { !accessibility }
  var canToggleInPlace: Bool { canCollapse && !previewOnly && !history }
  func lineLimit(revealed: Bool) -> Int? { canCollapse && !revealed ? Self.defaultLineLimit : nil }
}

// What colour and chevrons say, on every page:
// 1. The accent is kept for what a page is about to do or has chosen: its main action (Post,
//    Follow, a prominent or confirming button, the one New or Compose tool), a selection (the
//    chosen timeline, tab, segment, switch or tick), a menu's current value (rule 3) and the
//    unread dot. Text that acts when tapped inside what is read (links, mentions, hashtags, Show
//    more, the same in quote and article cards) and the interface's small text actions (Clear,
//    Load more, Read again, View poll on X) take the quiet link colour instead: the accent drawn
//    toward the label colour (`QuietLink`, `readingDisplay.link`, `readingLinkTint()`), as text
//    (a list's paging lines: `pagingAction()`). Beside other buttons or under a failure they are
//    a bordered capsule in the label colour (`quietCapsuleAction()`). The one action that
//    moves an empty page forward stays prominent (`emptyStateAction()`). Fixed colours keep their
//    meaning: the verified badge is system blue, destructive red, a like red, a repost green and
//    a saved bookmark filled. Settings' and Search's entry symbols mark places, not actions, and
//    keep the accent. Text that does nothing when tapped is never accent.
// 2. A row that opens another page or expands in place is a disclosure row: a primary label, an
//    optional secondary value and a tertiary chevron, pointing right to navigate (as a
//    `NavigationLink` row) and down or up to expand (`DisclosureRowStyle`). Neither the label
//    nor the chevron takes the accent.
// 3. A row that picks a value reads as the settings pages' menu pickers: a primary label, and the
//    value in the accent with an up-and-down chevron (`MenuPickerLabel`); a menu that is only
//    its value, such as a sort order, draws that value the same way (`MenuValueLabel`).
// 4. Sibling buttons in one row share one button style and height; at most one is prominent.
// 5. Destructive actions stay red; a dimmed look means disabled and nothing else.

/// A section that expands in place, drawn as a disclosure row. The system group's chevron stays
/// in the primary colour whatever the tint, so the row draws its own header.
struct DisclosureRowStyle: DisclosureGroupStyle {
  func makeBody(configuration: Configuration) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      DisclosureRowHeader(isExpanded: configuration.$isExpanded) { configuration.label }
      if configuration.isExpanded {
        // Several views in the content keep the system group's spacing between them.
        VStack(alignment: .leading) { configuration.content }
      }
    }
  }
}

/// The header of a disclosure row: the label in the primary colour and a tertiary chevron
/// pointing down, which turns to point up once open, as the system's disclosure group turns its
/// own. In a list, where each option keeps a row of its own, it heads the rows it reveals, and
/// the row's own height replaces the 44 pt minimum.
struct DisclosureRowHeader<Label: View>: View {
  @Binding var isExpanded: Bool
  var minHeight: CGFloat? = ReadingStyle.minimumTap
  @ViewBuilder let label: Label
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  var body: some View {
    Button {
      withAnimation(ReadingStyle.motion(reduced: reduceMotion)) { isExpanded.toggle() }
    } label: {
      HStack(spacing: ReadingStyle.columnSpacing) {
        label.foregroundStyle(Color.primary)
          .frame(maxWidth: .infinity, alignment: .leading)
        Image(systemName: "chevron.down")
          .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
          .rotationEffect(.degrees(isExpanded ? 180 : 0))
          .accessibilityHidden(true)
      }
      .frame(minHeight: minHeight).contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    // The drawn chevron is hidden from VoiceOver, so the state is spoken as the row's value.
    .accessibilityValue(isExpanded ? Text("Expanded") : Text("Collapsed"))
  }
}

extension DisclosureGroupStyle where Self == DisclosureRowStyle {
  static var row: DisclosureRowStyle { DisclosureRowStyle() }
}

/// A menu's label drawn as a settings menu picker row: the title in the primary colour, and the
/// current value with an up-and-down chevron in the accent. A hierarchical style inside a menu
/// label is a shade of the tint, so the title takes a concrete colour.
/// At accessibility sizes the value goes under the title and wraps instead of truncating.
struct MenuPickerLabel<Title: View, Value: View>: View {
  @ViewBuilder let title: Title
  @ViewBuilder let value: Value
  @Environment(\.dynamicTypeSize) private var dynamicType
  var body: some View {
    Group {
      if dynamicType.isAccessibilitySize {
        VStack(alignment: .leading, spacing: ReadingStyle.lineGap) {
          title.foregroundStyle(Color.primary)
          MenuValueLabel { value.fixedSize(horizontal: false, vertical: true) }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
      } else {
        HStack(spacing: ReadingStyle.columnSpacing) {
          title.foregroundStyle(Color.primary)
          Spacer(minLength: 12)
          MenuValueLabel { value }
        }
      }
    }
    .frame(minHeight: ReadingStyle.minimumTap).contentShape(Rectangle())
  }
}

/// A menu's label that is only its current value, such as an order above the rows it sorts: the
/// value and an up-and-down chevron in the accent, at full strength, across at least 44 pt.
/// A secondary style inside a menu label is a faded tint that reads as disabled, so callers set
/// no style of their own on it.
struct MenuValueLabel<Value: View>: View {
  @ViewBuilder let value: Value
  var body: some View {
    HStack(spacing: ReadingStyle.inlineGap) {
      value
      Image(systemName: "chevron.up.chevron.down").font(.caption)
    }
    .foregroundStyle(.tint)
    .frame(minHeight: ReadingStyle.minimumTap).contentShape(Rectangle())
  }
}

/// A link in post text while it is pressed: its colour at this opacity behind each line of the
/// link, a little past the glyphs, with a corner smaller than a badge's so it hugs the text.
nonisolated enum LinkPressHighlight {
  static let opacity: CGFloat = 0.14
  static let cornerRadius: CGFloat = 4
  static let outset = CGSize(width: 2, height: 1)
}

/// Reading actions occupy their full visible 44 pt row, without nearby-button hit expansion.
struct ReadingActionButton: View {
  @Environment(\.readingDisplay.link) private var readingLink
  let title: String
  var image: String? = nil
  let identifier: String
  /// A link set at the end of a line of text takes that text's size.
  var titleSize: CGFloat? = nil
  let action: () -> Void
  var body: some View {
    #if canImport(UIKit)
      BoundedPostButton(
        count: title, image: image, tint: readingLink, pending: false, selected: false,
        identifier: identifier, contentStyle: .reading, titleSize: titleSize, action: action
      ).fixedSize()
    #else
      Button(action: action) {
        HStack(spacing: ReadingStyle.inlineGap) {
          if let image { Image(systemName: image) }
          Text(title).font(titleSize.map { .system(size: $0) })
        }.minimumTapTarget(alignment: .leading)
      }.buttonStyle(.plain).foregroundStyle(readingLink).accessibilityIdentifier(identifier)
    #endif
  }
  private struct TitleWidthKey: Hashable {
    let title: String
    let sizeHalfPoints: Int
  }
  private static var titleWidthCache: [TitleWidthKey: CGFloat] = [:]

  /// The width one line of this title takes at a text size, to place it against that text.
  static func titleWidth(_ title: String, size: CGFloat) -> CGFloat {
    let key = TitleWidthKey(title: title, sizeHalfPoints: Int((size * 2).rounded()))
    if let cached = titleWidthCache[key] { return cached }
    #if canImport(UIKit)
      let font = UIFont.systemFont(ofSize: size)
    #else
      let font = NSFont.systemFont(ofSize: size)
    #endif
    let width = ceil((title as NSString).size(withAttributes: [.font: font]).width)
    if titleWidthCache.count > 64 { titleWidthCache.removeAll(keepingCapacity: true) }
    titleWidthCache[key] = width
    return width
  }
}

/// A stable avatar frame for images, missing URLs and image-loading states.
struct ReadingAvatar: View {
  let url: URL?
  let owner: AccountRef
  let images: any ImageLoading
  let environment: MediaEnvironment
  var diameter: CGFloat = ReadingStyle.avatar
  @Environment(\.displayScale) private var scale

  var body: some View {
    Group {
      if let request = TimelineImageRequestPlanner.avatarRequest(
        url: url, diameter: diameter, owner: owner, environment: environment, scale: scale)
      {
        RemoteImage(
          request: request, loader: images, contentMode: .fill,
          // A picture that cannot be read is the same person symbol as a missing one, as in the
          // timeline; it loads again when the network returns or the row reappears.
          showsRetryControl: false, avatarDiameter: diameter)
      } else {
        Image(systemName: "person.crop.circle.fill").resizable().scaledToFit()
          .foregroundStyle(.secondary)
      }
    }
    .frame(width: diameter, height: diameter).clipShape(Circle())
    .hairline(in: Circle())
  }
}

/// The one edge line: a single pixel inside the shape in the separator colour at 70%, so white or
/// black images and cards keep their outline on a matching page.
private struct Hairline<S: InsettableShape>: ViewModifier {
  let shape: S
  @Environment(\.displayScale) private var scale
  func body(content: Content) -> some View {
    content.overlay {
      shape.strokeBorder(
        .separator.opacity(ReadingStyle.hairlineOpacity), lineWidth: 1 / max(1, scale)
      )
      .allowsHitTesting(false)
    }
  }
}

private struct CategoryPickerStyle: ViewModifier {
  func body(content: Content) -> some View {
    FittedSegments {
      content.pickerStyle(.segmented)
    } fallback: {
      content.pickerStyle(.menu)
    }
  }
}

/// Fixed categories as segments across the offered width while every title fits at its natural
/// size; otherwise, and always at accessibility sizes, the fallback (a current-value menu).
/// `ViewThatFits` measures the segments at their ideal width and then gives them the whole row.
struct FittedSegments<Segments: View, Fallback: View>: View {
  @ViewBuilder let segments: Segments
  @ViewBuilder let fallback: Fallback
  @Environment(\.dynamicTypeSize) private var dynamicType
  var body: some View {
    if dynamicType.isAccessibilitySize {
      fallback
    } else {
      ViewThatFits(in: .horizontal) {
        segments
        fallback
      }
    }
  }
}

extension View {
  /// The column timeline rows use: the page inset, at most the reading width, centred beyond it.
  package func readingColumn() -> some View {
    padding(.horizontal, ReadingStyle.pageInset)
      .frame(maxWidth: ReadingStyle.readingWidth, alignment: .leading).frame(maxWidth: .infinity)
  }

  /// A secondary tool in a bar, such as Refresh, a page's settings or its options menu, reads
  /// in the label colour; the accent stays with the bar's confirming action (colour rule 1).
  func secondaryToolbarTool() -> some View { tint(.primary) }

  /// A tap target that reaches 13 pt above and below small text (44 pt around a footnote line)
  /// without adding to the layout, so the line keeps its own height.
  /// A control that ends a line keeps its text at the line's end with `.trailing`.
  func overhangingTarget(alignment: Alignment = .leading) -> some View {
    modifier(OverhangingTarget(alignment: alignment))
  }

  /// A small text control keeps its look but answers taps across at least 44×44 pt.
  /// Apply it to a button's label, where the button measures its tappable area.
  package func minimumTapTarget(alignment: Alignment = .center) -> some View {
    frame(
      minWidth: ReadingStyle.minimumTap, minHeight: ReadingStyle.minimumTap, alignment: alignment
    )
    .contentShape(Rectangle())
  }

  /// Fixed categories fill the row as a segmented control. When their titles do not fit, and at
  /// accessibility sizes where they grow with the text, the same picker becomes a menu.
  func categoryPickerStyle() -> some View { modifier(CategoryPickerStyle()) }

  /// Post text sizes for the in-app text size; apply once near the root.
  package func readingTypography(_ textSize: ReadingTextSize) -> some View {
    modifier(ReadingTypographyModifier(textSize: textSize))
  }

  /// The reader's line spacing for this text at `size`, or at the post text size when nil.
  /// Only the first few hundred characters decide its script.
  func readingLineSpacing(
    _ text: some StringProtocol, size: CGFloat? = nil, article: Bool = false
  ) -> some View {
    readingLineSpacing(
      cjk: ReadingLineHeight.isCJKDominant(text.prefix(400)), size: size, article: article)
  }
  func readingLineSpacing(
    _ text: AttributedString, size: CGFloat? = nil, article: Bool = false
  ) -> some View {
    readingLineSpacing(String(text.characters.prefix(400)), size: size, article: article)
  }
  /// The same spacing for a text whose script a row model already read.
  func readingLineSpacing(cjk: Bool, size: CGFloat? = nil, article: Bool = false) -> some View {
    modifier(ReadingLineSpacing(cjk: cjk, size: size, article: article))
  }

  /// The shared one-pixel edge inside `shape`; see `Hairline`.
  func hairline<S: InsettableShape>(in shape: S) -> some View {
    modifier(Hairline(shape: shape))
  }
  /// A hairline around media or a card with this corner.
  func hairline(cornerRadius: CGFloat = ReadingStyle.mediaRadius) -> some View {
    hairline(in: RoundedRectangle(cornerRadius: cornerRadius))
  }

  /// Badges laid over media read white on a dark scrim with a faint white edge, in either
  /// appearance, so they hold against light and dark images alike.
  func mediaBadge<S: InsettableShape>(in shape: S) -> some View {
    foregroundStyle(.white)
      .background(Color.black.opacity(0.68), in: shape)
      .overlay { shape.strokeBorder(.white.opacity(0.2), lineWidth: 0.5).allowsHitTesting(false) }
      .environment(\.colorScheme, .dark)
  }

  /// A passive badge over media in the one badge look (`MediaBadgeMetrics`): caption digits of
  /// one width, semibold, in a dark capsule. The caller places it `MediaBadgeMetrics.inset` in
  /// from the media's corner.
  func mediaBadgeLabel() -> some View {
    font(.caption.weight(.semibold).monospacedDigit())
      .padding(.horizontal, MediaBadgeMetrics.horizontalPadding)
      .padding(.vertical, MediaBadgeMetrics.verticalPadding)
      .mediaBadge(in: Capsule())
  }

  /// A control laid over media (ALT, a play capsule) in the badge's size and type, on clear
  /// glass instead of the passive badge's dark fill, so what acts reads apart from what only
  /// tells. In rows the glass stays still; see `FloatingGlass`.
  func mediaControlLabel(interactive: Bool = false) -> some View {
    font(.caption.weight(.semibold).monospacedDigit())
      .padding(.horizontal, MediaBadgeMetrics.horizontalPadding)
      .padding(.vertical, MediaBadgeMetrics.verticalPadding)
      .foregroundStyle(.white)
      .floatingGlass(in: Capsule(), style: .overMedia, interactive: interactive)
  }

  /// A card in the reading column: a faint fill, the card corner and a hairline. Its content
  /// sits `cardInset` in from the edge.
  func readingCard() -> some View {
    padding(ReadingStyle.cardInset).readingCardSurface()
  }

  /// The card's fill, corner and hairline around content that sets its own padding.
  func readingCardSurface(cornerRadius: CGFloat = ReadingStyle.cardRadius) -> some View {
    background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: cornerRadius))
      .hairline(cornerRadius: cornerRadius)
  }
}

extension View {
  /// A page with a bar of its own over the top of its scrolling content, or one at accessibility
  /// text sizes, ends that content at a hard edge, so text never shows through the bar's titles.
  /// The style changes in place, so the scroll view keeps its identity and position.
  func topBarScrollEdge(_ hard: Bool = true) -> some View {
    scrollEdgeEffectStyle(hard ? .hard : .automatic, for: .top)
  }
}

private struct OverhangingTarget: ViewModifier {
  let alignment: Alignment
  @Environment(\.dynamicTypeSize) private var dynamicType
  func body(content: Content) -> some View {
    // The target is the text plus 13 pt above and below (44 pt for a footnote line); the
    // layout keeps only the text, so wrapped lines never overlap their neighbours.
    let inset: CGFloat = dynamicType.isAccessibilitySize ? 0 : 13
    content.frame(minWidth: ReadingStyle.minimumTap, alignment: alignment)
      .padding(.vertical, inset)
      .contentShape([.interaction, .accessibility], Rectangle())
      .padding(.vertical, -inset)
  }
}
