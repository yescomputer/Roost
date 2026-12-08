import Foundation
import Testing

@testable import RoostNetworking

/// The `x-client-transaction-id` algorithm (plan decision D3) is verified here on synthetic
/// material against golden values from an independent reference implementation, and for internal
/// consistency (parse then compute, and encode then decode). The separate browser-generated
/// golden result is recorded in the channel probe report, alongside native WebKit comparisons.
struct XClientTransactionTests {
  /// The same synthetic key, frames and indices the reference computed its vectors from.
  static let key: [UInt8] = Array(1...48)
  static let indices = XClientTransactionIndices(all: [5, 12, 7, 3])
  static var frames: XClientTransactionFrames {
    var built: [[[Int]]] = []
    for frame in 0..<4 {
      var rows: [[Int]] = []
      for row in 0..<16 {
        rows.append((0..<11).map { column in (frame * 100 + row * 10 + column * 3) % 256 })
      }
      built.append(rows)
    }
    return XClientTransactionFrames(frames: built)
  }
  static let epoch = 1_682_924_400_000

  /// A page whose meta, frames and script parse to the reference material (as in
  /// `materialParsesThenComputesConsistently`). `frameOffset` perturbs the frames to model a
  /// different page load while keeping the same verification key.
  static func page(frameOffset: Int = 0) -> String {
    func d(_ frame: Int) -> String {
      let rows = (0..<16).map { row in
        (0..<11).map { column in String((frame * 100 + row * 10 + column * 3 + frameOffset) % 256) }
          .joined(separator: " ")
      }
      return "M0,0,0,0," + rows.joined(separator: "C")
    }
    func svg(_ index: Int) -> String {
      "<svg id=\"loading-x-anim-\(index)\"><path d=\"M0,0\"></path>"
        + "<path d=\"\(d(index))\"></path></svg>"
    }
    let meta =
      "<meta name=\"twitter-site-verification\" content=\"\(Data(key).base64EncodedString())\" />"
    return meta + (0..<4).map(svg).joined()
  }
  static let script = "(z[5],16)(z[12],16)(z[7],16)(z[3],16)"

  /// A header built the way a browser would, from the reference material.
  static func genuineHeader(method: String, path: String) throws -> String {
    let animation = try XClientTransaction.animationKey(key: key, frames: frames, indices: indices)
    return XClientTransaction.transactionID(
      method: method, path: path, key: key, animationKey: animation,
      timeMilliseconds: epoch + 12_345_678, random: 0x2a)
  }

  @Test func animationKeyMatchesTheReference() throws {
    let key = try XClientTransaction.animationKey(
      key: Self.key, frames: Self.frames, indices: Self.indices)
    #expect(key == "0360c51eb851eb8520a3d70a3d70a3d80a3d70a3d70a3d80c51eb851eb85200")
  }

  @Test func transactionIDsMatchTheReference() throws {
    let animation = try XClientTransaction.animationKey(
      key: Self.key, frames: Self.frames, indices: Self.indices)
    let cases: [(String, String, Int, UInt8, String)] = [
      (
        "GET", "/i/api/graphql/abc/HomeTimeline", Self.epoch + 12_345_678, 0x2a,
        "KisoKS4vLC0iIyAhJickJTo7ODk+Pzw9MjMwMTY3NDUKCwgJDg8MDQIDAAEGBwQFGhMaKirPktHiT0ZoUJ9E6tYfKSXaKQ"
      ),
      (
        "POST", "/i/api/1.1/account/settings.json", Self.epoch + 999_000, 0x00,
        "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8gISIjJCUmJygpKissLS4vMOcDAACTJ8/je2sB3h5kpgVbew/sAw"
      ),
      (
        "GET", "/", Self.epoch + 1_000, 0xff,
        "//79/Pv6+fj39vX08/Lx8O/u7ezr6uno5+bl5OPi4eDf3t3c29rZ2NfW1dTT0tHQz/7///9g40dJo6obhYeF1jHUQIe+/A"
      ),
    ]
    for (method, path, time, random, expected) in cases {
      let value = XClientTransaction.transactionID(
        method: method, path: path, key: Self.key, animationKey: animation, timeMilliseconds: time,
        random: random)
      #expect(value == expected)
      #expect(value.count == 94)
    }
  }

  @Test func decodeRecoversEveryField() throws {
    let animation = try XClientTransaction.animationKey(
      key: Self.key, frames: Self.frames, indices: Self.indices)
    let time = Self.epoch + 42_000_000
    let header = XClientTransaction.transactionID(
      method: "GET", path: "/home", key: Self.key, animationKey: animation, timeMilliseconds: time,
      random: 0x7b)
    let decoded = try XClientTransaction.decode(header)
    #expect(decoded.random == 0x7b)
    #expect(decoded.key == Self.key)
    #expect(decoded.trailer == 3)
    #expect(decoded.seconds == (time - Self.epoch) / 1000)
    #expect(decoded.hash16.count == 16)
  }

  /// The golden check reproduces a header's hash from the key it carries plus Roost's own frames
  /// and indices. Modelled here with synthetic material: recompute the animation key from the
  /// decoded key and rebuild the hash, then confirm re-encoding gives back the same header.
  @Test func aHeaderIsReproducedFromItsOwnDecodedKey() throws {
    let animation = try XClientTransaction.animationKey(
      key: Self.key, frames: Self.frames, indices: Self.indices)
    let time = Self.epoch + 5_000_000
    let header = XClientTransaction.transactionID(
      method: "POST", path: "/1.1/account/settings.json", key: Self.key, animationKey: animation,
      timeMilliseconds: time, random: 0x10)
    let decoded = try XClientTransaction.decode(header)
    let recomputed = try XClientTransaction.animationKey(
      key: decoded.key, frames: Self.frames, indices: Self.indices)
    let rebuilt = XClientTransaction.transactionID(
      method: "POST", path: "/1.1/account/settings.json", key: decoded.key,
      animationKey: recomputed, timeMilliseconds: time, random: decoded.random)
    #expect(rebuilt == header)
  }

  @Test func floatToHexMatchesKnownValues() {
    #expect(XClientTransaction.floatToHex(1.0) == "1")
    #expect(XClientTransaction.floatToHex(0.5) == ".8")
    #expect(XClientTransaction.floatToHex(0.25) == ".4")
    #expect(XClientTransaction.floatToHex(0.0) == "")
    #expect(XClientTransaction.floatToHex(XClientTransaction.round2(0.06)) == ".0f5c28f5c28f5c")
  }

  @Test func roundingHelpersMatchTheReference() {
    #expect(XClientTransaction.jsRound(2.5) == 3)
    #expect(XClientTransaction.jsRound(2.4) == 2)
    #expect(XClientTransaction.solve(255, min: 0, max: 1, floor: false) == 1.0)
    #expect(XClientTransaction.solve(0, min: 60, max: 360, floor: true) == 60.0)
    #expect(XClientTransaction.solve(128, min: -1, max: 1, floor: false) == 0.0)
  }

  @Test func bezierEndpointsAndOvershootingColorsMatchCSS() {
    #expect(XClientTransaction.cubicValue(curves: [0.2, -0.5, 0.8, 1.5], time: 0) == 0)
    #expect(XClientTransaction.cubicValue(curves: [0.2, -0.5, 0.8, 1.5], time: 1) == 1)
    // WebKit clamps interpolated rgb channels to 255 even when easing overshoots.
    let row = [240, 243, 246, 249, 252, 255, 3, 6, 9, 12, 15]
    let key = XClientTransaction.animate(row: row, target: 0)
    #expect(key == "f0f3f6100100")
  }

  // MARK: Golden check

  @Test func aGenuineHeaderPassesTheGoldenCheck() throws {
    let path = "/i/api/graphql/abc/HomeTimeline"
    let header = try Self.genuineHeader(method: "GET", path: path)
    let check = XClientTransaction.goldenCheck(
      header: header, method: "GET", path: path, homeHTML: Self.page(), ondemandScript: Self.script)
    #expect(check.materialParsed)
    #expect(check.headerDecoded)
    #expect(check.keyMatchesPage)
    #expect(check.headerReproduced)
    #expect(check.keyByteCount == Self.key.count)
  }

  @Test func aHeaderFromAnotherPageDoesNotReproduce() throws {
    // The same header checked against a page whose frames differ: its hash cannot be reproduced,
    // though the key meta still matches.
    let path = "/i/api/graphql/abc/HomeTimeline"
    let header = try Self.genuineHeader(method: "GET", path: path)
    let check = XClientTransaction.goldenCheck(
      header: header, method: "GET", path: path, homeHTML: Self.page(frameOffset: 1),
      ondemandScript: Self.script)
    #expect(check.keyMatchesPage)
    #expect(!check.headerReproduced)
  }

  @Test func theWrongRequestDoesNotReproduce() throws {
    // The header was made for a GET; checking it as a POST changes the hashed payload.
    let path = "/i/api/graphql/abc/HomeTimeline"
    let header = try Self.genuineHeader(method: "GET", path: path)
    let check = XClientTransaction.goldenCheck(
      header: header, method: "POST", path: path, homeHTML: Self.page(),
      ondemandScript: Self.script)
    #expect(check.keyMatchesPage)
    #expect(!check.headerReproduced)
  }

  @Test func aMalformedHeaderIsReportedWithoutReproducing() {
    let check = XClientTransaction.goldenCheck(
      header: "not base64!!!", method: "GET", path: "/", homeHTML: Self.page(),
      ondemandScript: Self.script)
    #expect(check.materialParsed)
    #expect(!check.headerDecoded)
    #expect(!check.keyMatchesPage)
    #expect(!check.headerReproduced)
    #expect(check.keyByteCount == nil)
  }

  // MARK: Parsing

  @Test func parseKeyDecodesTheVerificationMeta() throws {
    let raw = Data([9, 8, 7, 6, 5, 4, 3, 2, 1, 0])
    let html = """
      <html><head><meta charset="utf-8" />\
      <meta name="twitter-site-verification" content="\(raw.base64EncodedString())" />\
      </head><body></body></html>
      """
    #expect(try XClientTransaction.parseKey(homeHTML: html) == Array(raw))
  }

  @Test func parseFramesReadsTheSecondPathOfEachAnimation() throws {
    // Each frame's second path holds the numbers; the first path is decorative and ignored.
    func svg(_ index: Int, _ d: String) -> String {
      """
      <svg id="loading-x-anim-\(index)"><g><path d="M0,0decoy"></path>\
      <path d="\(d)"></path></g></svg>
      """
    }
    let html =
      "<html><body>"
      + svg(0, "M1,2C3 4 5C6 7 8") + svg(1, "M9,9C1 2 3") + svg(2, "M0,0C4 5 6")
      + svg(3, "M0,0C7 8 9") + "</body></html>"
    let frames = try XClientTransaction.parseFrames(homeHTML: html)
    try #require(frames.frames.count == 4)
    // "M1,2C3 4 5C6 7 8": drop nine characters -> "5C6 7 8", split on "C".
    #expect(frames.frames[0] == [[5], [6, 7, 8]])
    #expect(frames.frames[3] == [[9]])
  }

  @Test func parseIndicesReadsEveryKeyByteReference() throws {
    let script = "a=function(e){return f(u[5],16)+g(u[12],16)-h(u[7],16)*k(u[3],16)}"
    #expect(try XClientTransaction.parseIndices(ondemandScript: script).all == [5, 12, 7, 3])
  }

  @Test func materialParsesThenComputesConsistently() throws {
    // Encode the reference's own key, frames and indices into a page and script, then confirm
    // that parsing and computing reproduces the golden animation key end to end.
    func d(_ frame: Int) -> String {
      let rows = (0..<16).map { row in
        (0..<11).map { column in String((frame * 100 + row * 10 + column * 3) % 256) }
          .joined(separator: " ")
      }
      // Nine leading characters are dropped; the "C"-separated rows follow.
      return "M0,0,0,0," + rows.joined(separator: "C")
    }
    func svg(_ index: Int) -> String {
      "<svg id=\"loading-x-anim-\(index)\"><path d=\"M0,0\"></path>"
        + "<path d=\"\(d(index))\"></path></svg>"
    }
    let key = Data(Self.key)
    let html =
      "<meta name=\"twitter-site-verification\" content=\"\(key.base64EncodedString())\" />"
      + (0..<4).map(svg).joined()
    let script = "(z[5],16)(z[12],16)(z[7],16)(z[3],16)"
    let material = try XClientTransaction.material(homeHTML: html, ondemandScript: script)
    #expect(material.key == Self.key)
    let frames = try XClientTransaction.parseFrames(homeHTML: html)
    #expect(frames.frames[0][0] == [0, 3, 6, 9, 12, 15, 18, 21, 24, 27, 30])
    let golden = "0360c51eb851eb8520a3d70a3d70a3d80a3d70a3d70a3d80c51eb851eb85200"
    #expect(material.animationKey == golden)
  }

  // MARK: Failure paths
  //
  // Every parse and generation guard is exercised so the algorithm fails cleanly on malformed
  // material rather than producing a wrong header. This is what lets the live path (and the Debug
  // golden probe) report the read unavailable instead of sending garbage, independently of the live golden result.

  @Test func parseKeyRejectsAPageWithoutTheVerificationMeta() {
    #expect(throws: XClientTransactionError.keyTooShort) {
      try XClientTransaction.parseKey(homeHTML: "<html><head></head><body>no meta</body></html>")
    }
  }

  @Test func parseKeyRejectsMetaThatIsNotBase64() {
    let html = "<meta name=\"twitter-site-verification\" content=\"@@ not base64 @@\" />"
    #expect(throws: XClientTransactionError.keyTooShort) {
      try XClientTransaction.parseKey(homeHTML: html)
    }
  }

  @Test func parseFramesRejectsAPageWithNoLoadingAnimation() {
    #expect(throws: XClientTransactionError.noFrames) {
      try XClientTransaction.parseFrames(homeHTML: "<html><body></body></html>")
    }
  }

  @Test func parseFramesRejectsFewerThanFourFrames() {
    // Three well-formed frames still fail: the loading animation always ships four.
    func svg(_ index: Int) -> String {
      "<svg id=\"loading-x-anim-\(index)\"><path d=\"M0,0\"></path>"
        + "<path d=\"M0,0,0,0,0C1 2 3\"></path></svg>"
    }
    let html = "<body>" + (0..<3).map(svg).joined() + "</body>"
    #expect(throws: XClientTransactionError.noFrames) {
      try XClientTransaction.parseFrames(homeHTML: html)
    }
  }

  @Test func parseFramesRejectsAFrameMissingItsSecondPath() {
    let html = "<svg id=\"loading-x-anim-0\"><path d=\"M0,0decoy\"></path></svg>"
    #expect(throws: XClientTransactionError.malformedFrame) {
      try XClientTransaction.parseFrames(homeHTML: html)
    }
  }

  @Test func parseIndicesRejectsAScriptWithoutKeyByteReferences() {
    #expect(throws: XClientTransactionError.indicesMissing) {
      try XClientTransaction.parseIndices(ondemandScript: "function(){return 0}")
    }
  }

  @Test func animationKeyRejectsEmptyIndices() {
    #expect(throws: XClientTransactionError.indicesMissing) {
      try XClientTransaction.animationKey(
        key: Self.key, frames: Self.frames, indices: XClientTransactionIndices(all: []))
    }
  }

  @Test func animationKeyRejectsAKeyOfFiveBytesOrFewer() {
    #expect(throws: XClientTransactionError.keyTooShort) {
      try XClientTransaction.animationKey(
        key: [1, 2, 3, 4, 5], frames: Self.frames, indices: XClientTransactionIndices(all: [0]))
    }
  }

  @Test func animationKeyRejectsAnIndexBeyondTheKey() {
    // The row-source byte parses, but a frame-time index points past the six-byte key.
    #expect(throws: XClientTransactionError.indexOutOfRange) {
      try XClientTransaction.animationKey(
        key: [0, 0, 0, 0, 0, 0], frames: Self.frames,
        indices: XClientTransactionIndices(all: [0, 100]))
    }
  }

  @Test func animationKeyRejectsARowBeyondTheFrame() {
    // key[0] = 5 -> row index 5, but the selected frame (key[5] % 4 = 0) has only two rows.
    let frames = XClientTransactionFrames(frames: Array(repeating: [[0, 0], [0, 0]], count: 4))
    #expect(throws: XClientTransactionError.rowIndexOutOfRange) {
      try XClientTransaction.animationKey(
        key: [5, 0, 0, 0, 0, 0], frames: frames, indices: XClientTransactionIndices(all: [0]))
    }
  }

  @Test func animationKeyRejectsARowWithoutEnoughColumns() {
    // Row index 0 exists, but a colour animation needs at least seven numbers in the row.
    let frames = XClientTransactionFrames(frames: Array(repeating: [[1, 2, 3]], count: 4))
    #expect(throws: XClientTransactionError.malformedFrame) {
      try XClientTransaction.animationKey(
        key: [0, 0, 0, 0, 0, 0], frames: frames, indices: XClientTransactionIndices(all: [0]))
    }
  }

  @Test func decodeRejectsAValueThatIsNotBase64() {
    #expect(throws: XClientTransactionError.headerMalformed) {
      try XClientTransaction.decode("%% not base64 %%")
    }
  }

  @Test func decodeRejectsTooFewBytesForAHeader() {
    // A real header is random + key + 4 time + 16 hash + 1 trailer; three bytes cannot be one.
    #expect(throws: XClientTransactionError.headerMalformed) {
      try XClientTransaction.decode(Data([1, 2, 3]).base64EncodedString())
    }
  }

  @Test func decodeRejectsAHeaderThatLeavesNoKey() {
    // Exactly 22 bytes decodes to random + 21 fixed bytes, leaving zero key bytes.
    #expect(throws: XClientTransactionError.headerMalformed) {
      try XClientTransaction.decode(Data(Array(repeating: 0, count: 22)).base64EncodedString())
    }
  }

  @Test func parseIndicesAndAnimationKeyRejectExcessiveOrOverflowingFactorsWithoutTrapping() {
    let script = (0..<20).map { "parseInt(a[\($0)], 16)" }.joined(separator: ";")
    #expect(throws: XClientTransactionError.indicesMissing) {
      try XClientTransaction.parseIndices(ondemandScript: script)
    }
    let overflowing = XClientTransactionIndices(all: [0] + Array(repeating: 1, count: 20))
    let key = [UInt8](repeating: 15, count: 16)
    #expect(throws: XClientTransactionError.indicesMissing) {
      try XClientTransaction.animationKey(key: key, frames: Self.frames, indices: overflowing)
    }
  }
}
