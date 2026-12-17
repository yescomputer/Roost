import Foundation
import SwiftUI

/// Pure state machine for temporary long-press playback acceleration with horizontal slide
/// speed adjustment. Restores the prior rate when the gesture ends or playback interrupts.
nonisolated struct VideoHoldPlaybackRateModel: Sendable, Equatable {
  static let supportedRates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 2.5, 3.0]
  static let defaultHoldRate: Float = 2.0
  static let stepWidth: Double = 40

  private(set) var isActive = false
  private(set) var restoredRate: Float = 1.0
  private(set) var activeRate: Float = defaultHoldRate
  private var startIndex: Int = supportedRates.firstIndex(of: defaultHoldRate) ?? 5

  mutating func begin(currentRate: Float) -> Float {
    restoredRate = currentRate.isFinite && currentRate > 0 ? currentRate : 1.0
    startIndex = Self.supportedRates.firstIndex(of: Self.defaultHoldRate) ?? 5
    activeRate = Self.supportedRates[startIndex]
    isActive = true
    return activeRate
  }

  @discardableResult
  mutating func update(horizontalTranslation: Double) -> Float {
    guard isActive, horizontalTranslation.isFinite else { return activeRate }
    let steps = Int((horizontalTranslation / Self.stepWidth).rounded(.towardZero))
    let clamped = min(Self.supportedRates.count - 1, max(0, startIndex + steps))
    activeRate = Self.supportedRates[clamped]
    return activeRate
  }

  @discardableResult
  mutating func end() -> Float? {
    guard isActive else { return nil }
    isActive = false
    let restore = restoredRate
    restoredRate = 1.0
    activeRate = Self.defaultHoldRate
    return restore
  }

  /// One decimal for whole and half steps, two for quarter steps, with the locale's separator.
  static func formattedRate(_ rate: Float, locale: Locale = .current) -> String {
    let hundredths = Int((Double(rate) * 100).rounded())
    let digits = hundredths % 10 == 0 ? 1 : 2
    let value = (Double(hundredths) / 100).formatted(
      .number.precision(.fractionLength(digits)).locale(locale))
    return value + "×"
  }
}

struct VideoHoldRateToast: View {
  let rate: Float
  private var rateText: String { VideoHoldPlaybackRateModel.formattedRate(rate) }

  var body: some View {
    VStack(spacing: ReadingStyle.lineGap) {
      HStack(spacing: ReadingStyle.componentSpacing) {
        Image(systemName: "forward.fill")
          .font(.subheadline)
          .accessibilityHidden(true)
        Text(verbatim: rateText)
          .font(.headline.monospacedDigit())
      }
      Text("Slide to adjust speed")
        .font(.caption2)
        .foregroundStyle(.secondary)
    }
    .padding(.horizontal, ReadingStyle.cardInset)
    .padding(.vertical, ReadingStyle.columnSpacing)
    // Two lines read as a small card, not a pill; growth stops where the other gallery
    // controls stop.
    .floatingGlass(
      in: RoundedRectangle(cornerRadius: ReadingStyle.cardRadius, style: .continuous),
      style: .overMedia
    )
    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    .allowsHitTesting(false)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Playback speed \(rateText)")
    .accessibilityIdentifier("gallery-hold-rate-toast")
  }
}
