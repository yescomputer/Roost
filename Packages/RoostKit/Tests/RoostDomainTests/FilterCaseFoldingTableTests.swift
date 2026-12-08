import Foundation
import RoostDomain
import Testing

/// The folding table is precomputed; this re-derives every scalar from the platform's Unicode
/// data with the documented rule and requires the same answer.
struct FilterCaseFoldingTableTests {
  private static func derivedTarget(_ scalar: Unicode.Scalar) -> UInt32? {
    let properties = scalar.properties
    guard properties.changesWhenCaseFolded || properties.changesWhenLowercased else { return nil }
    let folded = String(scalar).folding(options: .caseInsensitive, locale: nil).unicodeScalars
    let lowered = properties.lowercaseMapping.unicodeScalars
    let target = folded.count == 1 ? folded.first : lowered.count == 1 ? lowered.first : nil
    guard let target, target != scalar else { return nil }
    return target.value
  }

  @Test func precomputedTableMatchesUnicodeForEveryScalar() {
    var foldMismatches: [UInt32] = []
    var members: [UInt32: Set<UInt32>] = [:]
    for value in UInt32(0)...0x10FFFF {
      guard let scalar = Unicode.Scalar(value) else { continue }
      let expected = Self.derivedTarget(scalar) ?? value
      if FilterCaseFolding.fold(scalar).value != expected { foldMismatches.append(value) }
      if expected != value { members[expected, default: []].insert(value) }
    }
    #expect(
      foldMismatches.isEmpty, "Regenerate FilterCaseFoldingTable: \(foldMismatches.prefix(8))")
    var equivalentMismatches: [UInt32] = []
    for (target, group) in members {
      guard let scalar = Unicode.Scalar(target) else { continue }
      if Set(FilterCaseFolding.equivalents(of: scalar)) != group.union([target]) {
        equivalentMismatches.append(target)
      }
    }
    #expect(equivalentMismatches.isEmpty)
    #expect(members.values.reduce(0) { $0 + $1.count } == 1_499)
  }
}
