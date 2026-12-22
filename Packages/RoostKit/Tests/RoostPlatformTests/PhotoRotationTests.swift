import CoreGraphics
import Foundation
import ImageIO
import RoostDomain
import Testing
import UniformTypeIdentifiers

@testable import RoostMedia

/// A turned photo: the crop is a part of the picture as turned, and the original stays.
struct PhotoRotationTests {
  /// 6 × 4, black but for one white pixel at the top left.
  private func corner() throws -> CGImage {
    let context = try #require(
      unsafe CGContext(
        data: nil, width: 6, height: 4, bitsPerComponent: 8, bytesPerRow: 24,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 6, height: 4))
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 3, width: 1, height: 1))
    return try #require(context.makeImage())
  }

  /// Where the white pixel is, from the top left.
  private func white(_ image: CGImage) throws -> [Int] {
    let bytes = try #require(image.dataProvider?.data as Data?)
    for y in 0..<image.height {
      for x in 0..<image.width where bytes[y * image.bytesPerRow + x * 4] > 200 { return [x, y] }
    }
    return []
  }

  @Test func eachTurnMovesTheCornerClockwise() throws {
    let image = try corner()
    let expected = [1: (4, 6, [3, 0]), 2: (6, 4, [5, 3]), 3: (4, 6, [0, 5])]
    #expect(try white(image) == [0, 0])
    for (turns, (width, height, position)) in expected {
      let turned = try PhotoUploadPreparation.turned(image, quarterTurns: turns)
      #expect(turned.width == width)
      #expect(turned.height == height)
      #expect(try white(turned) == position)
    }
  }

  @Test func theUploadIsTheChosenPartOfTheTurnedPhoto() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-rotation-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("SYNTHETIC-photo.png")
    try SyntheticPhotoFixture.write(to: file, width: 120, height: 80)
    let source = try PhotoUploadPreparation.inspectForEditing(file, mediaType: "image/png")
    let before = try Data(contentsOf: file)
    let crop = MediaPhotoCrop(
      x: 0, y: 0, width: 1, height: 0.5, sourceWidth: source.width, sourceHeight: source.height,
      sourceOrientation: source.orientation, quarterTurns: 1)
    let saved = try JSONDecoder().decode(
      DraftMediaEdit.self,
      from: JSONEncoder().encode(
        DraftMediaEdit(sourceSHA256: source.sha256, operation: .photoCrop(crop))))
    #expect(saved.operation == .photoCrop(crop))
    #expect(saved.isValid(for: "image/png"))
    try PhotoUploadPreparation.validateCrop(file, mediaType: "image/png", edit: saved)
    let pixels = try PhotoUploadPreparation.croppedPixels(
      file, mediaType: "image/png", edit: saved)
    #expect(pixels.width == 80)
    #expect(pixels.height == 60)
    let after = try Data(contentsOf: file)
    #expect(after == before)
  }

  @Test func aCropSavedBeforeTurnsExistedStillOpens() throws {
    let old =
      #"{"x":0,"y":0,"width":1,"height":1,"sourceWidth":4,"sourceHeight":3,"sourceOrientation":1}"#
    let crop = try JSONDecoder().decode(MediaPhotoCrop.self, from: Data(old.utf8))
    #expect(crop.quarterTurns == nil)
    #expect(crop.isValid)
  }
}
