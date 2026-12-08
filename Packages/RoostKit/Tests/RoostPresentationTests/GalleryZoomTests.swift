import CoreGraphics
import Testing

@testable import RoostUI

struct GalleryZoomTests {
  private let canvas = CGSize(width: 400, height: 600)
  private let image = CGSize(width: 1200, height: 1200)
  @Test func doubleTapZoomsAtTheTappedPointAndSecondTapResets() {
    let zoom = GalleryZoom().doubleTapped(at: CGPoint(x: 100, y: 300), canvas: canvas, image: image)
    #expect(zoom.scale == 3)
    #expect(zoom.offset == CGSize(width: 200, height: 0))
    #expect(zoom.doubleTapped(at: .zero, canvas: canvas, image: image) == GalleryZoom())
  }
  @Test func draggingReachesBothEdgesWithoutLosingTheImage() {
    let zoom = GalleryZoom(scale: 3)
    let right = zoom.transformed(
      translation: CGSize(width: 5000, height: 5000),
      anchor: CGPoint(x: 200, y: 300), canvas: canvas, image: image)
    #expect(right.offset == CGSize(width: 400, height: 300))
    let left = right.transformed(
      translation: CGSize(width: -5000, height: -5000),
      anchor: CGPoint(x: 200, y: 300), canvas: canvas, image: image)
    #expect(left.offset == CGSize(width: -400, height: -300))
  }
  @Test func unzoomedImagesStayCentredAndRotationReboundsTheImage() {
    #expect(
      GalleryZoom().transformed(
        translation: CGSize(width: 200, height: 300),
        anchor: .zero, canvas: canvas, image: image) == GalleryZoom())
    let rotated = GalleryZoom(scale: 3, offset: CGSize(width: 400, height: 300))
      .bounded(canvas: CGSize(width: 600, height: 400), image: image)
    #expect(rotated.offset == CGSize(width: 300, height: 300))
    let reset = rotated.transformed(factor: 0.001, anchor: .zero, canvas: canvas, image: image)
    #expect(reset == GalleryZoom())
  }
  @Test func wideImagesCannotBePannedVerticallyUntilTheyFillTheScreen() {
    let wide = CGSize(width: 2000, height: 500)
    let zoom = GalleryZoom(scale: 2).transformed(
      translation: CGSize(width: 100, height: 500),
      anchor: CGPoint(x: 200, y: 300), canvas: canvas, image: wide)
    #expect(zoom.offset == CGSize(width: 100, height: 0))
    let maximum = zoom.transformed(factor: 100, anchor: .zero, canvas: canvas, image: wide)
    #expect(maximum.scale == 6)
  }

  @Test func pinchingPastTheLimitsGivesWayAndReleaseReturnsInsideThem() {
    let canvas = CGSize(width: 400, height: 800)
    let image = CGSize(width: 1200, height: 800)
    let center = CGPoint(x: 200, y: 400)
    let shrinking = GalleryZoom().transformed(
      factor: 0.5, anchor: center, canvas: canvas, image: image, elastic: true)
    #expect(shrinking.scale < 1 && shrinking.scale >= 0.7 && shrinking.offset == .zero)
    #expect(
      GalleryZoom().transformed(factor: 0.5, anchor: center, canvas: canvas, image: image).scale
        == 1)
    let stretched = GalleryZoom(scale: 6).transformed(
      factor: 2, anchor: center, canvas: canvas, image: image, elastic: true)
    #expect(stretched.scale > 6 && stretched.scale < 12)
    #expect(
      GalleryZoom(scale: 6).transformed(factor: 2, anchor: center, canvas: canvas, image: image)
        .scale == 6)
    #expect(GalleryZoom.rubberBand(3) == 3)
  }
}
