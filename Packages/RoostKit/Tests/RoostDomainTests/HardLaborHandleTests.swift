import Foundation
import RoostDomain
import Testing

struct HardLaborHandleTests {
  /// The general rule `normalizeHandle` applies to any text; the ASCII path must agree with it.
  private static func reference(_ raw: String) -> String? {
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("@") { trimmed.removeFirst() }
    guard !trimmed.isEmpty, trimmed.unicodeScalars.count <= HardLaborFilterList.maximumHandleScalars
    else { return nil }
    let normalized = trimmed.precomposedStringWithCanonicalMapping.lowercased()
    guard
      normalized.unicodeScalars.allSatisfy({ scalar in
        !CharacterSet.whitespacesAndNewlines.contains(scalar)
          && !CharacterSet.controlCharacters.contains(scalar) && scalar != "@"
      })
    else { return nil }
    return normalized
  }

  @Test func asciiHandlesNormalizeLikeTheGeneralRule() {
    let alphabet: [UInt8] = Array(0...0x7F) + Array(repeating: UInt8(ascii: "a"), count: 64)
    var state: UInt64 = 0x5EED
    func next(_ bound: Int) -> Int {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return Int((state >> 33) % UInt64(bound))
    }
    var samples = ["", "@", "@@a", " @Alice ", "\t@Bob_1\n", "a b", "a\u{7F}", "A@B"]
    samples.append(String(repeating: "x", count: 64))
    samples.append("@" + String(repeating: "x", count: 65))
    for _ in 0..<5_000 {
      let length = next(70)
      samples.append(
        String(decoding: (0..<length).map { _ in alphabet[next(alphabet.count)] }, as: UTF8.self))
    }
    for sample in samples {
      #expect(HardLaborFilterList.normalizeHandle(sample) == Self.reference(sample), "\(sample)")
    }
    #expect(HardLaborFilterList.normalizeHandle("@Ｃafé") == Self.reference("@Ｃafé"))
  }

  @Test func decodingAcceptsCanonicalListsAndRejectsOthers() throws {
    let canonical = HardLaborFilterList(
      enabled: true, handles: ["Bob", "@alice", "carol", "alice"], updatedAt: nil)
    #expect(canonical.handles == ["alice", "bob", "carol"])
    let encoded = try JSONEncoder().encode(canonical)
    #expect(try JSONDecoder().decode(HardLaborFilterList.self, from: encoded) == canonical)
    for handles in [["bob", "alice"], ["alice", "alice"], ["Alice"], ["@alice"]] {
      let data = try JSONSerialization.data(withJSONObject: [
        "enabled": true, "handles": handles,
      ])
      #expect(throws: DecodingError.self) {
        try JSONDecoder().decode(HardLaborFilterList.self, from: data)
      }
    }
  }

  @Test func reusingCanonicalHandlesPreservesInvariantsAndRawInitStillCanonicalizes() throws {
    let fetchedAt = Date(timeIntervalSince1970: 1_700_000_000)
    let snapshot = HardLaborListedSnapshot(
      handles: [" @Bob ", "alice", "ALICE", "bad handle", "carol"], fetchedAt: fetchedAt)
    let fromSnapshot = HardLaborFilterList(enabled: true, snapshot: snapshot)
    #expect(fromSnapshot.enabled)
    #expect(fromSnapshot.handles == ["alice", "bob", "carol"])
    #expect(fromSnapshot.updatedAt == fetchedAt)
    #expect(
      fromSnapshot
        == HardLaborFilterList(enabled: true, handles: snapshot.handles, updatedAt: fetchedAt))
    #expect(fromSnapshot.makeMatcher().matches("@BOB"))
    let encoded = try JSONEncoder().encode(fromSnapshot)
    #expect(try JSONDecoder().decode(HardLaborFilterList.self, from: encoded) == fromSnapshot)

    let disabledFromSnapshot = HardLaborFilterList(enabled: false, snapshot: snapshot)
    #expect(!disabledFromSnapshot.enabled)
    #expect(disabledFromSnapshot.handles == ["alice", "bob", "carol"])
    #expect(disabledFromSnapshot.makeMatcher().isEmpty)

    let disabled = fromSnapshot.withEnabled(false)
    #expect(disabled == disabledFromSnapshot)
    #expect(disabled.makeMatcher().isEmpty)
    let reenabled = disabled.withEnabled(true)
    #expect(reenabled == fromSnapshot)
    #expect(reenabled.makeMatcher().matches("carol"))

    let raw = HardLaborFilterList(
      enabled: true, handles: ["@Zed", "alpha", "ALPHA", "bad\nhandle"], updatedAt: nil)
    #expect(raw.handles == ["alpha", "zed"])
  }
}
