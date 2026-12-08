import Foundation
import RoostLinks

public enum TextCoordinates {
  public static func utf16(_ range: TextOffsets, in text: String, unit: TextIndexUnit)
    -> TextOffsets?
  {
    TextCoordinateMap(text, unit: unit).utf16(range, unit: unit)
  }
}

/// Converts and checks text offsets. UTF-16 boundaries are checked through `String.Index`
/// directly; the per-scalar table is built only for documents indexed by Unicode scalar.
struct TextCoordinateMap {
  private let text: String
  /// The UTF-16 offset where each scalar starts, plus the end; empty unless built for scalars.
  private let boundaries: [Int]

  init(_ text: String, unit: TextIndexUnit) {
    self.text = text
    guard unit == .unicodeScalar else {
      boundaries = []
      return
    }
    var boundaries = [0]
    boundaries.reserveCapacity(text.utf16.count + 1)
    var offset = 0
    for scalar in text.unicodeScalars {
      offset += scalar.utf16.count
      boundaries.append(offset)
    }
    self.boundaries = boundaries
  }

  /// Whether `offset` falls between two Unicode scalars (or at either end) of the text.
  func isScalarBoundary(utf16 offset: Int) -> Bool {
    let utf16 = text.utf16
    guard offset >= 0, offset <= utf16.count else { return false }
    let index = utf16.index(utf16.startIndex, offsetBy: offset)
    return index.samePosition(in: text.unicodeScalars) != nil
  }

  /// The scalar offset at a UTF-16 boundary; requires the map built for `.unicodeScalar`.
  func scalarOffset(utf16 offset: Int) -> Int? {
    var low = 0
    var high = boundaries.count
    while low < high {
      let middle = (low + high) / 2
      if boundaries[middle] < offset { low = middle + 1 } else { high = middle }
    }
    return low < boundaries.count && boundaries[low] == offset ? low : nil
  }

  func utf16(_ range: TextOffsets, unit: TextIndexUnit) -> TextOffsets? {
    guard range.start >= 0, range.end >= range.start else { return nil }
    switch unit {
    case .unicodeScalar:
      guard range.end < boundaries.count else { return nil }
      return TextOffsets(boundaries[range.start], boundaries[range.end])
    case .utf16:
      guard isScalarBoundary(utf16: range.start), isScalarBoundary(utf16: range.end) else {
        return nil
      }
      return range
    }
  }
}

/// Validates and renders a `TextDocument` into display text and UTF-16 runs in a fixed order:
/// verify revision and coordinates -> normalize targets -> resolve overlaps by explicit kind
/// priority (so `@`/`#` inside a URL cannot become independent mentions or hashtags) -> compute
/// display edits (hiding trailing media/quote links only when they sit at the exact end and match
/// an associated attachment, never mid-body occurrences) -> remap all surviving ranges -> validate
/// output boundaries. Malformed entities drop locally without discarding the post text.
public enum TextRenderer {
  private struct Candidate {
    let index: Int
    let range: TextOffsets
    let entity: TextEntity
    let target: TextTarget?
  }
  private struct Edit {
    let range: TextOffsets
    let replacement: String
    var delta: Int { replacement.utf16.count - range.length }
  }

  public static func render(
    _ document: TextDocument, recognizeEntities: Bool = true, maximumEntities: Int = 10_000
  ) -> RenderedText {
    var issues: [TextIssue] = []
    let inputCoordinates = TextCoordinateMap(document.rawText, unit: document.indexUnit)
    var entities = document.entities
    if recognizeEntities {
      entities += TextRecognizer.entities(in: document, coordinates: inputCoordinates)
    }
    var candidates: [Candidate] = []
    if entities.count > maximumEntities { issues.append(TextIssue(.budgetExceeded)) }
    for (index, entity) in entities.prefix(max(0, maximumEntities)).enumerated() {
      guard entity.textRevision == document.textRevision else {
        issues.append(TextIssue(.staleRevision, entityIndex: index))
        continue
      }
      guard let range = inputCoordinates.utf16(entity.range, unit: document.indexUnit),
        range.length > 0
      else {
        issues.append(TextIssue(.invalidRange, entityIndex: index))
        continue
      }
      let target: TextTarget?
      switch entity.kind {
      case .url, .media, .quote:
        guard let url = SafeTextURL.parse(entity.expandedURL) ?? SafeTextURL.parse(entity.rawURL)
        else {
          issues.append(TextIssue(.invalidURL, entityIndex: index))
          continue
        }
        target = .url(url)
      case .mention: target = .user(id: entity.targetID, name: entity.value ?? "")
      case .hashtag: target = .hashtag(entity.value ?? "")
      case .cashtag: target = .cashtag(entity.value ?? "")
      default: target = nil
      }
      candidates.append(Candidate(index: index, range: range, entity: entity, target: target))
    }
    candidates.sort {
      if $0.range.start != $1.range.start { return $0.range.start < $1.range.start }
      if $0.entity.kind.priority != $1.entity.kind.priority {
        return $0.entity.kind.priority < $1.entity.kind.priority
      }
      return $0.index < $1.index
    }
    var selected: [Candidate] = []
    var lastInteractiveEnd = 0
    for candidate in candidates {
      if candidate.entity.kind.isInteractive {
        guard candidate.range.start >= lastInteractiveEnd else {
          issues.append(TextIssue(.overlap, entityIndex: candidate.index))
          continue
        }
        lastInteractiveEnd = candidate.range.end
      }
      selected.append(candidate)
    }
    let source = document.rawText as NSString
    var edits: [Edit] = []
    for edit in document.displayEdits {
      guard edit.textRevision == document.textRevision else {
        issues.append(TextIssue(.staleRevision))
        continue
      }
      guard let range = inputCoordinates.utf16(edit.range, unit: document.indexUnit),
        range.length > 0
      else {
        issues.append(TextIssue(.invalidRange))
        continue
      }
      edits.append(Edit(range: range, replacement: edit.replacement))
    }
    for candidate in selected where [.url, .media, .quote].contains(candidate.entity.kind) {
      let raw = source.substring(
        with: NSRange(location: candidate.range.start, length: candidate.range.length))
      let suffix = source.substring(from: candidate.range.end)
      if [.media, .quote].contains(candidate.entity.kind), candidate.entity.associatedAttachment,
        candidate.entity.rawURL == raw,
        suffix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      {
        edits.append(Edit(range: candidate.range, replacement: ""))
      } else if let display = candidate.entity.display, !display.isEmpty,
        candidate.entity.rawURL == raw
      {
        edits.append(Edit(range: candidate.range, replacement: display))
      }
    }
    edits = edits.enumerated().sorted {
      if $0.element.range.start != $1.element.range.start {
        return $0.element.range.start < $1.element.range.start
      }
      if $0.element.range.end != $1.element.range.end {
        return $0.element.range.end < $1.element.range.end
      }
      return $0.offset < $1.offset
    }.map(\.element)
    var accepted: [Edit] = []
    var end = 0
    for edit in edits {
      guard edit.range.start >= end else {
        issues.append(TextIssue(.overlap))
        continue
      }
      accepted.append(edit)
      end = edit.range.end
    }
    var output = ""
    var previous = 0
    for edit in accepted {
      output += source.substring(
        with: NSRange(location: previous, length: edit.range.start - previous))
      output += edit.replacement
      previous = edit.range.end
    }
    output += source.substring(from: previous)
    func remap(_ position: Int, trailing: Bool) -> Int {
      var delta = 0
      for edit in accepted {
        if position <= edit.range.start { break }
        if position < edit.range.end {
          return edit.range.start + delta + (trailing ? edit.replacement.utf16.count : 0)
        }
        delta += edit.delta
      }
      return position + delta
    }
    let outputCoordinates = TextCoordinateMap(output, unit: .utf16)
    let runs = selected.compactMap { item -> TextRun? in
      let range = TextOffsets(
        remap(item.range.start, trailing: false), remap(item.range.end, trailing: true))
      guard range.length > 0, outputCoordinates.utf16(range, unit: .utf16) != nil else {
        return nil
      }
      return TextRun(utf16Range: range, kind: item.entity.kind, target: item.target)
    }
    return RenderedText(
      text: output, sourceRevision: document.textRevision, runs: runs, issues: issues)
  }
}
