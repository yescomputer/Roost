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
  @Test func onlyTheSavedContentNoteUsesTheNavigationSubtitle() {
    #expect(
      ReadingStatusPlacement.resolve(
        hasContent: true, offline: false, saved: true, failed: false,
        modernNavigation: true, titleHidden: false) == .savedSubtitle)
    #expect(
      ReadingStatusPlacement.resolve(
        hasContent: true, offline: false, saved: false, failed: false,
        modernNavigation: true, titleHidden: false) == .none)
  }
  @Test(arguments: [false, true])
  func offlineAlwaysKeepsTheStatusStrip(saved: Bool) {
    for modern in [false, true] {
      #expect(
        ReadingStatusPlacement.resolve(
          hasContent: true, offline: true, saved: saved, failed: false,
          modernNavigation: modern, titleHidden: false) == .bar)
    }
  }
  @Test(arguments: [false, true])
  func actionableFailuresNeverMoveIntoTheNavigationTitle(modern: Bool) {
    for hidden in [false, true] {
      #expect(
        ReadingStatusPlacement.resolve(
          hasContent: true, offline: true, saved: true, failed: true,
          modernNavigation: modern, titleHidden: hidden) == .bar)
    }
  }
  @Test(arguments: [false, true])
  func oldSystemsAndHiddenTitlesKeepTheStatusStrip(saved: Bool) {
    #expect(
      ReadingStatusPlacement.resolve(
        hasContent: true, offline: true, saved: saved, failed: false,
        modernNavigation: false, titleHidden: false) == .bar)
    #expect(
      ReadingStatusPlacement.resolve(
        hasContent: true, offline: true, saved: saved, failed: false,
        modernNavigation: true, titleHidden: true) == .bar)
    #expect(
      ReadingStatusPlacement.resolve(
        hasContent: false, offline: true, saved: saved, failed: true,
        modernNavigation: true, titleHidden: true) == .none)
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
