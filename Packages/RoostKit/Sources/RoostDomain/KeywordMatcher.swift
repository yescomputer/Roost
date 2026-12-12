import Foundation

/// Immutable literal substring search for a validated KeywordFilterList. Both sides use NFC
/// followed by one single-scalar fold, exactly as FilterPattern's case-insensitive literals.
/// Folding's idempotence is checked over every Unicode scalar in KeywordMatcherTests.
public struct KeywordMatcher: Sendable {
  // TimelineFilters travels through the view hierarchy. Keep its immutable tables behind
  // one reference and use the same failure links even for a single pattern.
  private let automaton: Automaton?
  public static let empty = KeywordMatcher(keywords: [])
  public var isEmpty: Bool { automaton == nil }

  init(keywords: [String]) {
    var folded: [[UInt32]] = []
    folded.reserveCapacity(keywords.count)
    for keyword in keywords {
      guard !keyword.unicodeScalars.isEmpty else { continue }
      folded.append(keyword.unicodeScalars.map(Self.foldedValue(of:)))
    }
    guard !folded.isEmpty else {
      automaton = nil
      return
    }
    if folded.count > 1 {
      folded.sort { $0.lexicographicallyPrecedes($1) }
      var unique: [[UInt32]] = []
      unique.reserveCapacity(folded.count)
      for pattern in folded {
        if let previous = unique.last, pattern.starts(with: previous) {
          continue
        }
        unique.append(pattern)
      }
      folded = unique
    }
    automaton = Automaton(sortedPrefixFreePatterns: folded)
  }

  public func matches(_ text: String) -> Bool {
    automaton?.matches(text) ?? false
  }

  @inline(__always)
  private static func foldASCII(_ byte: UInt8) -> UInt8 {
    (byte >= 0x41 && byte <= 0x5A) ? (byte &+ 32) : byte
  }

  @inline(__always)
  private static func foldedValue(of scalar: Unicode.Scalar) -> UInt32 {
    let value = scalar.value
    if value < 0x80 {
      return (value >= 0x41 && value <= 0x5A) ? (value &+ 32) : value
    }
    return FilterCaseFolding.fold(scalar).value
  }

  /// Flat CSR Aho-Corasick automaton over folded Unicode scalars with O(1) root ASCII lookup.
  private final class Automaton: Sendable {
    private struct BuildNode {
      var firstChild: Int32 = -1
      var lastChild: Int32 = -1
      var nextSibling: Int32 = -1
      var incomingScalar: UInt32 = 0
      var isMatch = false
    }

    private struct Node: Sendable {
      var edgeStart: Int32
      var edgeCount: Int32
      var fail: Int32
      var isMatch: Bool
    }

    private let nodes: [Node]
    private let edgeScalars: [UInt32]
    private let edgeTargets: [Int32]
    private let rootASCII: [Int32]
    private let rootNonASCII: [UInt32: Int32]
    private let hasASCIIOnlyPattern: Bool

    init(sortedPrefixFreePatterns patterns: [[UInt32]]) {
      var totalScalars = 0
      var hasASCIIOnly = false
      for pattern in patterns {
        totalScalars += pattern.count
        if !hasASCIIOnly, pattern.allSatisfy({ $0 < 0x80 }) {
          hasASCIIOnly = true
        }
      }
      self.hasASCIIOnlyPattern = hasASCIIOnly

      // Sorted insertion discovers every node's children in strictly ascending scalar order
      // without per-node dictionaries or extra sorting passes.
      var buildNodes: [BuildNode] = []
      buildNodes.reserveCapacity(totalScalars + 1)
      buildNodes.append(BuildNode())
      for pattern in patterns {
        var state = 0
        for scalar in pattern {
          let last = Int(buildNodes[state].lastChild)
          if last != -1, buildNodes[last].incomingScalar == scalar {
            state = last
            continue
          }
          let next = Int32(buildNodes.count)
          buildNodes.append(BuildNode(incomingScalar: scalar))
          if last == -1 {
            buildNodes[state].firstChild = next
          } else {
            buildNodes[last].nextSibling = next
          }
          buildNodes[state].lastChild = next
          state = Int(next)
        }
        buildNodes[state].isMatch = true
      }

      let stateCount = buildNodes.count
      var nodes: [Node] = []
      nodes.reserveCapacity(stateCount)
      var edgeScalars: [UInt32] = []
      edgeScalars.reserveCapacity(max(0, stateCount - 1))
      var edgeTargets: [Int32] = []
      edgeTargets.reserveCapacity(max(0, stateCount - 1))
      for index in 0..<stateCount {
        let start = Int32(edgeScalars.count)
        var child = buildNodes[index].firstChild
        while child != -1 {
          let childIndex = Int(child)
          edgeScalars.append(buildNodes[childIndex].incomingScalar)
          edgeTargets.append(child)
          child = buildNodes[childIndex].nextSibling
        }
        let count = Int32(edgeScalars.count) - start
        nodes.append(
          Node(edgeStart: start, edgeCount: count, fail: 0, isMatch: buildNodes[index].isMatch))
      }
      buildNodes.removeAll()

      var rootASCII: [Int32] = []
      var rootNonASCII: [UInt32: Int32] = [:]
      let rootStart = Int(nodes[0].edgeStart)
      let rootEnd = rootStart + Int(nodes[0].edgeCount)
      for edgeIndex in rootStart..<rootEnd {
        let scalar = edgeScalars[edgeIndex]
        let target = edgeTargets[edgeIndex]
        if scalar < 0x80 {
          if rootASCII.isEmpty { rootASCII = [Int32](repeating: 0, count: 128) }
          rootASCII[Int(scalar)] = target
        } else {
          rootNonASCII[scalar] = target
        }
      }

      // Compute failure links in BFS order and propagate suffix matches so lookup stays O(1).
      var queue: [Int32] = []
      queue.reserveCapacity(max(0, stateCount - 1))
      for edgeIndex in rootStart..<rootEnd {
        queue.append(edgeTargets[edgeIndex])
      }
      var head = 0
      while head < queue.count {
        let state = Int(queue[head])
        head += 1
        let stateFail = Int(nodes[state].fail)
        let edgeStart = Int(nodes[state].edgeStart)
        let edgeEnd = edgeStart + Int(nodes[state].edgeCount)
        for edgeIndex in edgeStart..<edgeEnd {
          let scalar = edgeScalars[edgeIndex]
          let child = Int(edgeTargets[edgeIndex])
          let nextFail = Self.transition(
            from: stateFail, scalar: scalar, nodes: nodes,
            edgeScalars: edgeScalars, edgeTargets: edgeTargets,
            rootASCII: rootASCII, rootNonASCII: rootNonASCII)
          nodes[child].fail = Int32(nextFail)
          if nodes[nextFail].isMatch { nodes[child].isMatch = true }
          queue.append(Int32(child))
        }
      }

      self.nodes = nodes
      self.edgeScalars = edgeScalars
      self.edgeTargets = edgeTargets
      self.rootASCII = rootASCII
      self.rootNonASCII = rootNonASCII
    }

    func matches(_ text: String) -> Bool {
      if !hasASCIIOnlyPattern {
        for byte in text.utf8 where byte >= 0x80 {
          return matchesNormalized(text)
        }
        return false
      }
      var state = 0
      var iterator = text.utf8.makeIterator()
      while let byte = iterator.next() {
        if byte >= 0x80 {
          return matchesNormalized(text)
        }
        let foldedByte = KeywordMatcher.foldASCII(byte)
        if state == 0 {
          state = Int(rootASCII[Int(foldedByte)])
          if state == 0 { continue }
        } else {
          state = Self.transition(
            from: state, scalar: UInt32(foldedByte), nodes: nodes,
            edgeScalars: edgeScalars, edgeTargets: edgeTargets,
            rootASCII: rootASCII, rootNonASCII: rootNonASCII)
        }
        // A later combining scalar can turn an ASCII hit into a miss after NFC.
        if state != 0, nodes[state].isMatch {
          while let remaining = iterator.next() {
            if remaining >= 0x80 {
              return matchesNormalized(text)
            }
          }
          return true
        }
      }
      return false
    }

    private func matchesNormalized(_ text: String) -> Bool {
      var state = 0
      for scalar in text.precomposedStringWithCanonicalMapping.unicodeScalars {
        let value = KeywordMatcher.foldedValue(of: scalar)
        state = Self.transition(
          from: state, scalar: value, nodes: nodes,
          edgeScalars: edgeScalars, edgeTargets: edgeTargets,
          rootASCII: rootASCII, rootNonASCII: rootNonASCII)
        if state != 0, nodes[state].isMatch { return true }
      }
      return false
    }

    private static func transition(
      from state: Int, scalar: UInt32, nodes: [Node],
      edgeScalars: [UInt32], edgeTargets: [Int32],
      rootASCII: [Int32], rootNonASCII: [UInt32: Int32]
    ) -> Int {
      var current = state
      while current != 0 {
        if let target = findEdge(
          scalar, in: nodes[current], edgeScalars: edgeScalars, edgeTargets: edgeTargets)
        {
          return Int(target)
        }
        current = Int(nodes[current].fail)
      }
      if scalar < 0x80 {
        return rootASCII.isEmpty ? 0 : Int(rootASCII[Int(scalar)])
      }
      return Int(rootNonASCII[scalar] ?? 0)
    }

    @inline(__always)
    private static func findEdge(
      _ scalar: UInt32, in node: Node, edgeScalars: [UInt32], edgeTargets: [Int32]
    ) -> Int32? {
      let count = Int(node.edgeCount)
      guard count > 0 else { return nil }
      let start = Int(node.edgeStart)
      if count == 1 {
        return edgeScalars[start] == scalar ? edgeTargets[start] : nil
      }
      var low = start
      var high = start + count - 1
      while low <= high {
        let mid = low + ((high - low) >> 1)
        let key = edgeScalars[mid]
        if key == scalar { return edgeTargets[mid] }
        if key < scalar { low = mid + 1 } else { high = mid - 1 }
      }
      return nil
    }
  }
}
