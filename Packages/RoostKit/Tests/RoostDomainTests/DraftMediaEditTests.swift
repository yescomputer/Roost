import Foundation
import RoostDomain
import Testing

struct DraftMediaEditTests {
  private let hash = String(repeating: "a", count: 64)
  @Test func editsKeepExactTimesAndRejectInvalidSelectionsAndTypes() throws {
    let trim = MediaVideoTrim(
      start: .init(value: 1501, timescale: 600), end: .init(value: 2701, timescale: 600))
    let edit = DraftMediaEdit(sourceSHA256: hash, operation: .videoTrim(trim))
    #expect(edit.isValid(for: "video/mp4") && !edit.isValid(for: "image/gif"))
    #expect(try JSONDecoder().decode(DraftMediaEdit.self, from: JSONEncoder().encode(edit)) == edit)
    for time in [
      MediaEditTime(value: -1, timescale: 600), .init(value: 1, timescale: 0),
      .init(value: 601, timescale: 1),
    ] {
      #expect(!time.isValid)
    }
    #expect(!MediaVideoTrim(start: trim.end, end: trim.start).isValid)
    #expect(!MediaVideoTrim(start: trim.start, end: trim.start).isValid)
    for invalid in [Double.nan, .infinity, -0.1, 1.1] {
      let crop = MediaPhotoCrop(
        x: invalid, y: 0, width: 1, height: 1, sourceWidth: 64, sourceHeight: 32,
        sourceOrientation: 1)
      #expect(!crop.isValid)
    }
    let crop = MediaPhotoCrop(
      x: 0.25, y: 0, width: 0.5, height: 1, sourceWidth: 64, sourceHeight: 32, sourceOrientation: 6)
    #expect(
      DraftMediaEdit(sourceSHA256: hash, operation: .photoCrop(crop)).isValid(for: "image/png"))
    #expect(
      !DraftMediaEdit(sourceSHA256: "not-a-hash", operation: .photoCrop(crop)).isValid(
        for: "image/png"))
  }
}
