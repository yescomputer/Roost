import Foundation

/// Where a carousel stands, for its passive badge: the short "1/4" in every language, with the
/// whole "1 of 4" for VoiceOver. The badge only tells, so it never grows into a sentence.
nonisolated struct MediaPositionBadge: Equatable {
  let index: Int
  let count: Int
  var text: String { "\(index + 1)/\(count)" }
  var accessibilityLabel: String { String(localized: "\(index + 1) of \(count)") }
}
