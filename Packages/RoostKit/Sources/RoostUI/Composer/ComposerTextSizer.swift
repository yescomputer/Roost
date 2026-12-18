#if canImport(UIKit)
  import UIKit

  nonisolated struct ComposerTextMeasurement: Sendable, Equatable {
    let height: CGFloat
    let isScrollEnabled: Bool
    let usedPrefixShortCircuit: Bool
  }

  /// Measures a composer text view, short-circuiting long drafts only when a composed-sequence-safe
  /// prefix already proves the full text exceeds `maximumHeight` with margin.
  @MainActor final class ComposerTextSizer {
    private struct LayoutConfiguration: Equatable {
      let viewID: ObjectIdentifier
      let width: CGFloat
      let line: CGFloat
      let font: UIFont?
      let textContainerInset: UIEdgeInsets
      let lineFragmentPadding: CGFloat
      let lineBreakMode: NSLineBreakMode
      let semanticContentAttribute: UISemanticContentAttribute
      let textAlignment: NSTextAlignment
      let legibilityWeight: UILegibilityWeight
    }

    private struct Overflow {
      let layout: LayoutConfiguration
      let prefix: NSAttributedString
      let height: CGFloat
    }

    private var probe: UITextView?
    private var overflow: Overflow?

    func reset() {
      overflow = nil
      probe = nil
    }

    func measure(
      _ view: UITextView, width: CGFloat, maximumHeight: CGFloat, bodySize: CGFloat
    ) -> ComposerTextMeasurement {
      // UIKit may still have the previous font when SwiftUI proposes a new text size.
      let environmentFont = ComposerTextEditor.font(bodySize)
      let line = ceil(
        environmentFont.lineHeight + view.textContainerInset.top + view.textContainerInset.bottom)
      let length = view.textStorage.length
      let size = CGSize(width: width, height: .greatestFiniteMagnitude)
      let prefixLimit =
        view.markedTextRange.map {
          max(0, view.offset(from: view.beginningOfDocument, to: $0.start))
        } ?? length
      if length >= 768, prefixLimit >= 512, width.isFinite, maximumHeight.isFinite,
        maximumHeight > 0, view.textContainer.maximumNumberOfLines == 0,
        view.textContainer.exclusionPaths.isEmpty,
        exceedsLimit(
          view, size: size, line: line, font: environmentFont, maximumHeight: maximumHeight,
          prefixLimit: prefixLimit)
      {
        return ComposerTextMeasurement(
          height: maximumHeight, isScrollEnabled: true, usedPrefixShortCircuit: true)
      }

      overflow = nil
      let natural = length == 0 ? line : view.sizeThatFits(size).height
      let height = min(maximumHeight, max(44, natural, line))
      return ComposerTextMeasurement(
        height: height, isScrollEnabled: natural > height, usedPrefixShortCircuit: false)
    }

    private func exceedsLimit(
      _ view: UITextView, size: CGSize, line: CGFloat, font: UIFont, maximumHeight: CGFloat,
      prefixLimit: Int
    ) -> Bool {
      let storage = view.textStorage
      // Do not rely on the last line of a truncated paragraph to decide overflow.
      let threshold =
        maximumHeight + max(44, ceil(max(font.lineHeight, view.font?.lineHeight ?? 0) * 2))
      let configuration = LayoutConfiguration(
        viewID: ObjectIdentifier(view),
        width: size.width,
        line: line,
        font: view.font,
        textContainerInset: view.textContainerInset,
        lineFragmentPadding: view.textContainer.lineFragmentPadding,
        lineBreakMode: view.textContainer.lineBreakMode,
        semanticContentAttribute: Self.resolvedSemanticContentAttribute(for: view),
        textAlignment: view.textAlignment,
        legibilityWeight: view.traitCollection.legibilityWeight)

      if let cached = overflow, configuration == cached.layout, cached.height > threshold,
        cached.prefix.length <= prefixLimit, cached.prefix.length < storage.length
      {
        let range = NSRange(location: 0, length: cached.prefix.length)
        if storage.mutableString.rangeOfComposedCharacterSequences(for: range) == range,
          storage.attributedSubstring(from: range).isEqual(to: cached.prefix)
        {
          return true
        }
      }

      // A wide editor or a run of emoji can fit many UTF-16 units on one line.
      // The second probe is only worth doing when it still avoids at least half the text.
      for length in [512, 2048]
      where (length == 512 || storage.length >= 4096) && length <= prefixLimit {
        let range = storage.mutableString.rangeOfComposedCharacterSequences(
          for: NSRange(location: 0, length: length))
        guard range.length <= prefixLimit, range.length < storage.length,
          range.length <= length + 256
        else { continue }
        let prefix = storage.attributedSubstring(from: range)
        let scratch = probe ?? UITextView()
        probe = scratch
        scratch.adjustsFontForContentSizeCategory = false
        scratch.textContainerInset = configuration.textContainerInset
        scratch.textContainer.lineFragmentPadding = configuration.lineFragmentPadding
        scratch.textContainer.lineBreakMode = configuration.lineBreakMode
        scratch.semanticContentAttribute = configuration.semanticContentAttribute
        scratch.textAlignment = configuration.textAlignment
        scratch.font = configuration.font
        scratch.attributedText = prefix
        let height = scratch.sizeThatFits(size).height
        if height.isFinite, height > threshold {
          overflow = Overflow(layout: configuration, prefix: prefix, height: height)
          return true
        }
      }
      return false
    }

    private static func resolvedSemanticContentAttribute(for view: UITextView)
      -> UISemanticContentAttribute
    {
      if view.semanticContentAttribute != .unspecified {
        return view.semanticContentAttribute
      }
      return view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        ? .forceRightToLeft : .forceLeftToRight
    }
  }
#endif
