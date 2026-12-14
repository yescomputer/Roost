import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostUI

#if canImport(UIKit)
  import CoreGraphics
  import SwiftUI
  import UIKit
#endif

struct AppearanceRefinementTests {
  /// One row per decision of `ReadingStatusPlacement.resolve`: offline or a retryable failure
  /// always keeps the strip, and only the saved-content note may use the visible title.
  struct StatusPlacementCase: Sendable, CustomTestStringConvertible {
    let hasContent: Bool, offline: Bool, saved: Bool, failed: Bool, titleHidden: Bool
    let expected: ReadingStatusPlacement
    var testDescription: String {
      "content:\(hasContent) offline:\(offline) saved:\(saved) failed:\(failed) "
        + "hidden:\(titleHidden) -> \(expected)"
    }
  }
  static let statusPlacementCases: [StatusPlacementCase] = [
    // Nothing on screen, or nothing to report, shows no status.
    .init(
      hasContent: false, offline: true, saved: true, failed: true, titleHidden: false,
      expected: .none),
    .init(
      hasContent: false, offline: true, saved: false, failed: true, titleHidden: true,
      expected: .none),
    .init(
      hasContent: true, offline: false, saved: false, failed: false, titleHidden: false,
      expected: .none),
    // The passive saved note moves into the subtitle only while the title is visible.
    .init(
      hasContent: true, offline: false, saved: true, failed: false, titleHidden: false,
      expected: .savedSubtitle),
    .init(
      hasContent: true, offline: false, saved: true, failed: false, titleHidden: true,
      expected: .bar),
    // Offline keeps the strip whether or not saved content is shown or the title is hidden.
    .init(
      hasContent: true, offline: true, saved: false, failed: false, titleHidden: false,
      expected: .bar),
    .init(
      hasContent: true, offline: true, saved: true, failed: false, titleHidden: false,
      expected: .bar),
    .init(
      hasContent: true, offline: true, saved: true, failed: false, titleHidden: true,
      expected: .bar),
    // A retryable failure keeps the strip on its own, without being offline.
    .init(
      hasContent: true, offline: false, saved: false, failed: true, titleHidden: false,
      expected: .bar),
    .init(
      hasContent: true, offline: false, saved: true, failed: true, titleHidden: false,
      expected: .bar),
    .init(
      hasContent: true, offline: true, saved: true, failed: true, titleHidden: true,
      expected: .bar),
  ]
  @Test(arguments: statusPlacementCases)
  func statusPlacementKeepsOfflineAndFailuresInTheStrip(_ row: StatusPlacementCase) {
    #expect(
      ReadingStatusPlacement.resolve(
        hasContent: row.hasContent, offline: row.offline, saved: row.saved, failed: row.failed,
        titleHidden: row.titleHidden) == row.expected)
  }
  @Test func settingsExampleHasNoResourceThatCouldStartAnImageMediaOrTranslationRead() {
    let post = PostAppearancePreviewData.post
    #expect(post.available && !post.readOnlyHistory && post.id != nil)
    #expect(post.author?.avatar == nil && post.author?.bannerURL == nil)
    #expect(post.media.isEmpty && post.article == nil && post.quote == nil && post.card == nil)
    #expect(post.translation == nil && post.translatable == true)
    #expect(post.counts[.views] != nil && post.counts[.likes] != nil)
    #expect(post.text?.characters.contains("读") == true)
  }
  @Test func draggingUsesTheCopiedCanonicalLinkAndRejectsHistoryMissingAndUnavailableRows() {
    let sample = PostAppearancePreviewData.post
    #expect(
      sample.draggingLink?.absoluteString == "https://x.com/roost/status/appearance-preview-post")
    #expect(sample.draggingLink == sample.canonicalLink)
    var history = sample
    history.readOnlyHistory = true
    #expect(history.draggingLink == nil && history.canonicalLink == sample.canonicalLink)
    for id in [PostIdentity(postID: "unavailable"), nil] {
      let unavailable = PostRowModel(
        id: id, owner: sample.owner, revision: 1, author: sample.author, text: nil,
        createdAt: nil, counts: [:], media: [], quote: nil, repostedBy: nil,
        article: nil, available: id == nil)
      #expect(unavailable.draggingLink == nil)
    }
  }
  #if canImport(UIKit)
    @Test @MainActor func accentSwatchesRenderDistinctOriginalImages() {
      for scheme in [ColorScheme.light, .dark] {
        var centerPixels: Set<[UInt8]> = []
        for choice in AccentChoice.allCases {
          let image = choice.swatchImage(colorScheme: scheme, displayScale: 3)
          #expect(image.renderingMode == .alwaysOriginal)
          guard let cgImage = image.cgImage else {
            Issue.record("Missing CGImage for \(choice)")
            continue
          }
          var pixel: [UInt8] = [0, 0, 0, 0]
          // The context draws into `pixel` after it is created, so it must live inside the
          // buffer's scope; `&pixel` is valid only for the initializer call itself.
          pixel.withUnsafeMutableBytes { bytes in
            let context = unsafe CGContext(
              data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
              space: CGColorSpaceCreateDeviceRGB(),
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.draw(
              cgImage,
              in: CGRect(
                x: -(cgImage.width / 2), y: -(cgImage.height / 2),
                width: cgImage.width, height: cgImage.height))
          }
          #expect(pixel[3] == 255)
          centerPixels.insert(pixel)
        }
        #expect(centerPixels.count == AccentChoice.allCases.count)
      }
    }
  #endif
}
