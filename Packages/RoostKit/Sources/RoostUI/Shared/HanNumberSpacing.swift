import Foundation

/// Chinese copy sets a space between a number and the unit after it ("5 分钟前", "1 天"); the
/// system's formats write them closed up. The space never breaks a line.
nonisolated enum HanNumberSpacing {
  static func spaced(_ text: String) -> String {
    var output = ""
    var previous: Unicode.Scalar?
    for scalar in text.unicodeScalars {
      if let previous, (0x30...0x39).contains(previous.value),
        (0x4E00...0x9FFF).contains(scalar.value)
      {
        output.unicodeScalars.append("\u{A0}")
      }
      output.unicodeScalars.append(scalar)
      previous = scalar
    }
    return output
  }
}

/// The system's narrow relative time ("5m ago"), spaced as the rest of the Chinese interface.
nonisolated struct NarrowRelativeDateStyle: DiscreteFormatStyle, Sendable {
  private var base: Date.AnchoredRelativeFormatStyle
  private var spaces: Bool

  init(_ date: Date, locale: Locale) {
    base = Date.AnchoredRelativeFormatStyle(
      anchor: date, allowedFields: [.minute, .hour, .day], presentation: .named,
      unitsStyle: .narrow, locale: locale)
    spaces = locale.language.languageCode?.identifier == "zh"
  }

  func format(_ value: Date) -> String {
    let text = base.format(value)
    return spaces ? HanNumberSpacing.spaced(text) : text
  }
  func discreteInput(before input: Date) -> Date? { base.discreteInput(before: input) }
  func discreteInput(after input: Date) -> Date? { base.discreteInput(after: input) }
  func locale(_ locale: Locale) -> Self {
    var copy = self
    copy.base = base.locale(locale)
    copy.spaces = locale.language.languageCode?.identifier == "zh"
    return copy
  }
}
