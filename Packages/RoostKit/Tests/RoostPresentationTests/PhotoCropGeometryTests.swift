import CoreGraphics
import Foundation
import RoostDomain
import Testing

@testable import RoostUI

struct PhotoCropGeometryTests {
  @Test func bannerCannotShrinkPastFourTimesZoomOrTheExportMinimum() throws {
    for (source, minimum) in [
      (CGSize(width: 1200, height: 800), CGSize(width: 300, height: 100)),
      (CGSize(width: 6000, height: 2000), CGSize(width: 1500, height: 500)),
      (CGSize(width: 600, height: 400), CGSize(width: 300, height: 100)),
      (CGSize(width: 240, height: 240), CGSize(width: 240, height: 80)),
    ] {
      let geometry = PhotoCropGeometry(source: source)
      let initial = try #require(
        geometry.preset(.banner, within: CGRect(x: 0, y: 0, width: 1, height: 1)))
      for handle in PhotoCropHandle.allCases where handle != .move {
        let translation = CGSize(
          width: -CGFloat(handle.horizontal) * 10000,
          height: -CGFloat(handle.vertical) * 10000)
        let cropped = geometry.drag(
          handle, from: initial, translation: translation,
          imageSize: CGSize(width: 300, height: 200), aspect: .banner)
        #expect(abs(cropped.width * source.width - minimum.width) < 0.000001)
        #expect(abs(cropped.height * source.height - minimum.height) < 0.000001)
        let repeated = geometry.drag(
          handle, from: cropped, translation: translation,
          imageSize: CGSize(width: 300, height: 200), aspect: .banner)
        #expect(abs(repeated.width * source.width - minimum.width) < 0.000001)
        #expect(abs(repeated.height * source.height - minimum.height) < 0.000001)
      }
    }
  }

  @Test func bannerCropUsesThreeToOnePixelsAndRetainsItsRatioWhileDragging() throws {
    let geometry = PhotoCropGeometry(source: CGSize(width: 600, height: 400))
    let initial = try #require(
      geometry.preset(.banner, within: CGRect(x: 0, y: 0, width: 1, height: 1)))
    #expect(initial == CGRect(x: 0, y: 0.25, width: 1, height: 0.5))
    let changed = geometry.drag(
      .topLeft, from: initial, translation: CGSize(width: 60, height: 40),
      imageSize: CGSize(width: 300, height: 200), aspect: .banner)
    #expect(changed != initial)
    #expect(abs(changed.width * 600 / (changed.height * 400) - 3) < 0.000001)
  }
  @Test func dragUsesTheDisplayedImageScaleAndKeepsTheOppositeEdge() {
    let geometry = PhotoCropGeometry(source: CGSize(width: 2000, height: 1000))
    let original = CGRect(x: 0.1, y: 0.2, width: 0.6, height: 0.5)
    let half = geometry.drag(
      .left, from: original, translation: CGSize(width: 80, height: 0),
      imageSize: CGSize(width: 400, height: 200), aspect: .free)
    #expect(abs(half.minX - 0.3) < 0.000001)
    #expect(abs(half.maxX - original.maxX) < 0.000001)
    #expect(half.minY == original.minY && half.height == original.height)
    let doubleScale = geometry.drag(
      .left, from: original, translation: CGSize(width: 160, height: 0),
      imageSize: CGSize(width: 800, height: 400), aspect: .free)
    #expect(doubleScale == half)
  }

  @Test func movingClampsWithoutResizingAndTheImageFrameExcludesLetterboxing() {
    let geometry = PhotoCropGeometry(source: CGSize(width: 2000, height: 1000))
    let moved = geometry.drag(
      .move, from: CGRect(x: 0.1, y: 0.2, width: 0.6, height: 0.5),
      translation: CGSize(width: 5000, height: -5000), imageSize: CGSize(width: 400, height: 200),
      aspect: .free)
    #expect(moved == CGRect(x: 0.4, y: 0, width: 0.6, height: 0.5))
    #expect(
      PhotoCropGeometry.imageFrame(
        source: CGSize(width: 2000, height: 1000),
        canvas: CGSize(width: 400, height: 400)) == CGRect(x: 0, y: 100, width: 400, height: 200))
    #expect(
      PhotoCropGeometry.imageFrame(
        source: CGSize(width: 1000, height: 2000),
        canvas: CGSize(width: 400, height: 400)) == CGRect(x: 100, y: 0, width: 200, height: 400))
  }

  @Test(arguments: PhotoCropAspect.allCases, PhotoCropHandle.allCases)
  func handlesStayInTheSourceAndPreserveTheChosenPixelRatio(
    _ aspect: PhotoCropAspect, _ handle: PhotoCropHandle
  ) throws {
    for source in [CGSize(width: 4000, height: 3000), CGSize(width: 3000, height: 4000)] {
      let geometry = PhotoCropGeometry(source: source)
      let original = try #require(
        geometry.preset(aspect, within: CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6)))
      for movement in [
        CGSize(width: -10000, height: -3000), CGSize(width: 10000, height: 3000),
        CGSize(width: 34, height: -29),
      ] {
        let selected = geometry.drag(
          handle, from: original, translation: movement,
          imageSize: CGSize(width: 320, height: 240), aspect: aspect)
        let crop = MediaPhotoCrop(
          x: selected.minX, y: selected.minY, width: selected.width,
          height: selected.height, sourceWidth: Int(source.width), sourceHeight: Int(source.height),
          sourceOrientation: 1)
        #expect(crop.isValid)
        #expect(selected.width * source.width >= 1 - 0.000001)
        #expect(selected.height * source.height >= 1 - 0.000001)
        if let ratio = aspect.normalizedRatio(source: source) {
          #expect(abs(selected.width / selected.height - ratio) < 0.000001)
        }
      }
    }
  }

  @Test func squareAndOriginalPresetsUseUprightPixelsAndKeepTheCenter() throws {
    let source = CGSize(width: 4000, height: 3000)
    let geometry = PhotoCropGeometry(source: source)
    let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
    let square = try #require(geometry.preset(.square, within: whole))
    #expect(square == CGRect(x: 0.125, y: 0, width: 0.75, height: 1))
    #expect(square.width * source.width == square.height * source.height)
    #expect(geometry.preset(.original, within: whole) == whole)
    #expect(
      geometry.drag(
        .topLeft, from: square, translation: CGSize(width: CGFloat.nan, height: 0),
        imageSize: CGSize(width: 400, height: 300), aspect: .free) == square)
  }
}
