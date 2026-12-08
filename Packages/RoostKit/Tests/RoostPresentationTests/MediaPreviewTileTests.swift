import CoreGraphics
import SwiftUI
import Testing

@testable import RoostUI

@MainActor struct MediaPreviewTileTests {
  @Test(arguments: [CGFloat(180), 408, 680])
  func tallImagesStayWithinTheReadingHeightWithoutChangingColumnWidth(width: CGFloat) throws {
    let renderer = ImageRenderer(
      content: MediaPreviewTile(aspectRatio: 0.5, maximumHeight: 450) { Color.blue })
    renderer.scale = 1
    renderer.proposedSize = ProposedViewSize(width: width, height: nil)
    let image = try #require(renderer.cgImage)
    #expect(abs(CGFloat(image.width) - width) <= 1)
    #expect(abs(CGFloat(image.height) - min(width * 2, 450)) <= 1)
  }

  @Test(arguments: [CGFloat.zero, -1, .infinity, .nan])
  func invalidAspectRatiosRenderAFiniteSquare(ratio: CGFloat) throws {
    let renderer = ImageRenderer(content: MediaPreviewTile(aspectRatio: ratio) { Color.blue })
    renderer.proposedSize = ProposedViewSize(width: 180, height: nil)
    let image = try #require(renderer.cgImage)
    #expect(image.width == 180 && image.height == 180)
  }
  @Test(arguments: [CGFloat(180), 408, 600], [CGFloat(0.25), 2.4, 6])
  func fillScaledMediaStaysInsideTheProposedCell(width: CGFloat, sourceRatio: CGFloat) throws {
    let context = try #require(
      unsafe CGContext(
        data: nil, width: Int(100 * sourceRatio), height: 100, bitsPerComponent: 8,
        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let image = try #require(context.makeImage())
    let ratio = min(2, max(0.5, sourceRatio))
    let renderer = ImageRenderer(
      content: MediaPreviewTile(aspectRatio: ratio) {
        Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
      })
    renderer.scale = 1
    renderer.proposedSize = ProposedViewSize(width: width, height: nil)
    let rendered = try #require(renderer.cgImage)
    #expect(abs(CGFloat(rendered.width) - width) <= 1)
    #expect(abs(CGFloat(rendered.height) - width / ratio) <= 1)
  }
}
