import CryptoKit
import Foundation
import RoostIdentity
import Testing

/// The helpers replace `String(format:)` calls whose output names files and travels in upload
/// requests, so they are compared byte for byte with the C formatting they replace.
struct DigestTests {
  @Test func lowercaseHexMatchesPrintfForEveryByte() {
    let bytes = (0...255).map(UInt8.init)
    let expected = bytes.map { unsafe String(format: "%02x", $0) }.joined()
    #expect(bytes.lowercaseHex == expected)
    #expect([UInt8]().lowercaseHex == "")
    #expect([0, 9, 10, 255].map(UInt8.init).lowercaseHex == "00090aff")
  }

  @Test func digestsEncodeAsBefore() {
    let data = Data("roost".utf8)
    let digests: [any Sequence<UInt8>] = [
      SHA256.hash(data: data), Insecure.MD5.hash(data: data), Insecure.SHA1.hash(data: data),
    ]
    for digest in digests {
      let expected = digest.map { unsafe String(format: "%02x", $0) }.joined()
      #expect(digest.lowercaseHex == expected)
    }
    #expect(
      Data().sha256Hex == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
  }

  @Test(arguments: [
    (0, 2), (9, 2), (10, 2), (59, 2), (100, 2), (255, 2), (0, 3), (998, 3), (999, 3),
    (1_000, 3), (-1, 3), (-5, 2), (-12, 2), (-123, 6), (999_999, 6), (0, 8), (45_599, 19),
    (Int.max, 19), (Int.min, 20), (7, 0), (-7, 0),
  ])
  func zeroPaddedMatchesPrintf(value: Int, width: Int) {
    let expected = unsafe String(format: "%0\(width)ld", value)
    #expect(value.zeroPadded(toWidth: width) == expected)
    if Int32(exactly: value) != nil {
      // The replaced call sites used `%0Nd`, which reads 32 bits; identical in that range.
      let narrow = unsafe String(format: "%0\(width)d", value)
      #expect(value.zeroPadded(toWidth: width) == narrow)
    }
  }
}
