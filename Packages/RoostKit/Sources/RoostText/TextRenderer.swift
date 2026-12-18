public import Foundation
import RoostLinks

public enum TextCoordinates {
  public static func utf16(_ range: TextOffsets, in text: String, unit: TextIndexUnit)
    -> TextOffsets?
  {
    if unit == .utf16 {
      guard range.start >= 0, range.end >= range.start else { return nil }
      let utf16 = text.utf16
      guard range.end <= utf16.count else { return nil }
      let start = utf16.index(utf16.startIndex, offsetBy: range.start)
      let end = utf16.index(start, offsetBy: range.end - range.start)
      guard start.samePosition(in: text.unicodeScalars) != nil,
        end.samePosition(in: text.unicodeScalars) != nil
      else {
        return nil
      }
      return range
    }
    var coordinates = TextCoordinateMap(text, unit: unit)
    return coordinates.utf16(range, unit: unit)
  }
}

/// Converts and checks text offsets. UTF-16 code units and per-scalar tables are built lazily
/// on demand so unannotated plain text avoids extra allocations while annotated or edited
/// documents validate boundaries and slice in O(1) per offset.
struct TextCoordinateMap {
  private let text: String
  private let unit: TextIndexUnit
  /// The UTF-16 offset where each scalar starts, plus the end; built lazily for `.unicodeScalar`.
  private var boundaries: [Int]?
  /// Contiguous UTF-16 code units of `text`; built lazily when UTF-16 validation or slicing runs.
  private var utf16Units: [UInt16]?

  init(_ text: String, unit: TextIndexUnit) {
    self.text = text
    self.unit = unit
  }

  mutating func codeUnits() -> [UInt16] {
    if let utf16Units { return utf16Units }
    let units = Array(text.utf16)
    utf16Units = units
    return units
  }

  private mutating func scalarBoundaries() -> [Int] {
    if let boundaries { return boundaries }
    var table = [0]
    table.reserveCapacity(text.utf8.count + 1)
    var offset = 0
    for scalar in text.unicodeScalars {
      offset += scalar.utf16.count
      table.append(offset)
    }
    boundaries = table
    return table
  }

  /// Whether `offset` falls between two Unicode scalars (or at either end) of `units`.
  static func isScalarBoundary(utf16 offset: Int, in units: [UInt16]) -> Bool {
    guard offset >= 0, offset <= units.count else { return false }
    if offset == 0 || offset == units.count { return true }
    return !(UTF16.isLeadSurrogate(units[offset - 1]) && UTF16.isTrailSurrogate(units[offset]))
  }

  /// The scalar offset at a UTF-16 boundary; requires the map built for `.unicodeScalar`.
  mutating func scalarOffset(utf16 offset: Int) -> Int? {
    guard unit == .unicodeScalar else { return nil }
    let table = scalarBoundaries()
    var low = 0
    var high = table.count
    while low < high {
      let middle = low + (high - low) / 2
      if table[middle] < offset { low = middle + 1 } else { high = middle }
    }
    return low < table.count && table[low] == offset ? low : nil
  }

  mutating func utf16(_ range: TextOffsets, unit: TextIndexUnit) -> TextOffsets? {
    guard range.start >= 0, range.end >= range.start else { return nil }
    switch unit {
    case .unicodeScalar:
      guard self.unit == .unicodeScalar else { return nil }
      let table = scalarBoundaries()
      guard range.end < table.count else { return nil }
      return TextOffsets(table[range.start], table[range.end])
    case .utf16:
      let units = codeUnits()
      guard Self.isScalarBoundary(utf16: range.start, in: units),
        Self.isScalarBoundary(utf16: range.end, in: units)
      else {
        return nil
      }
      return range
    }
  }
}

/// Validates and renders a `TextDocument` into display text and UTF-16 runs in a fixed order:
/// verify revision and coordinates -> normalize targets -> resolve overlaps by explicit kind
/// priority (so `@`/`#` inside a URL cannot become independent mentions or hashtags) -> compute
/// display edits (hiding trailing media, quote, card and article links only when they sit at the
/// exact end and match an associated attachment, never mid-body occurrences) -> remap all
/// surviving ranges -> validate output boundaries. Malformed entities drop locally without
/// discarding the post text.
public enum TextRenderer {
  private struct Candidate {
    let index: Int
    let range: TextOffsets
    let entity: TextEntity
    let target: TextTarget?
  }

  private struct PendingEdit {
    let order: Int
    let range: TextOffsets
    let replacement: String
  }

  private struct AcceptedEdit {
    let range: TextOffsets
    let replacement: String
    let replacementUTF16Length: Int
    let deltaBefore: Int
    let deltaAfter: Int
  }

  /// `recognizedURLDisplay` shortens the web addresses found in plain text (a bio has no link
  /// entities of its own); links the document lists keep their own display text.
  public static func render(
    _ document: TextDocument, recognizeEntities: Bool = true, maximumEntities: Int = 10_000,
    recognizedURLDisplay: ((URL) -> String)? = nil
  ) -> RenderedText {
    var issues: [TextIssue] = []
    var inputCoordinates = TextCoordinateMap(document.rawText, unit: document.indexUnit)
    var entities = document.entities
    if recognizeEntities {
      var recognized = TextRecognizer.entities(in: document, coordinates: &inputCoordinates)
      if let recognizedURLDisplay {
        recognized = recognized.map { entity in
          guard entity.kind == .url, let url = SafeTextURL.parse(entity.rawURL) else {
            return entity
          }
          return TextEntity(
            range: entity.range, kind: entity.kind, textRevision: entity.textRevision,
            rawURL: entity.rawURL, expandedURL: entity.expandedURL,
            display: recognizedURLDisplay(url), value: entity.value, targetID: entity.targetID)
        }
      }
      if !recognized.isEmpty { entities += recognized }
    }
    if entities.count > maximumEntities { issues.append(TextIssue(.budgetExceeded)) }
    if entities.isEmpty && document.displayEdits.isEmpty {
      return RenderedText(
        text: document.rawText, sourceRevision: document.textRevision, runs: [], issues: issues)
    }

    let cappedCount = min(entities.count, max(0, maximumEntities))
    var candidates: [Candidate] = []
    candidates.reserveCapacity(cappedCount)
    for (index, entity) in entities.prefix(cappedCount).enumerated() {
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
    selected.reserveCapacity(candidates.count)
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

    var edits: [PendingEdit] = []
    edits.reserveCapacity(document.displayEdits.count)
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
      edits.append(PendingEdit(order: edits.count, range: range, replacement: edit.replacement))
    }

    var cachedTrailingWhitespaceStart: Int?
    for candidate in selected
    where candidate.entity.kind == .url || candidate.entity.kind == .media
      || candidate.entity.kind == .quote
    {
      guard let rawURL = candidate.entity.rawURL else { continue }
      let hidesTrailing: Bool
      if candidate.entity.associatedAttachment {
        let trailingStart: Int
        if let cachedTrailingWhitespaceStart {
          trailingStart = cachedTrailingWhitespaceStart
        } else {
          let start = Self.trailingWhitespaceStartUTF16(
            in: document.rawText, utf16Count: inputCoordinates.codeUnits().count)
          cachedTrailingWhitespaceStart = start
          trailingStart = start
        }
        hidesTrailing = candidate.range.end >= trailingStart
      } else {
        hidesTrailing = false
      }
      let replacement: String
      if hidesTrailing {
        replacement = ""
      } else if let display = candidate.entity.display, !display.isEmpty {
        replacement = display
      } else {
        continue
      }
      guard Self.matchesRawSlice(rawURL, range: candidate.range, in: inputCoordinates.codeUnits())
      else {
        continue
      }
      edits.append(
        PendingEdit(order: edits.count, range: candidate.range, replacement: replacement))
    }

    if edits.isEmpty {
      let runs = selected.map {
        TextRun(utf16Range: $0.range, kind: $0.entity.kind, target: $0.target)
      }
      return RenderedText(
        text: document.rawText, sourceRevision: document.textRevision, runs: runs, issues: issues)
    }

    edits.sort {
      if $0.range.start != $1.range.start { return $0.range.start < $1.range.start }
      if $0.range.end != $1.range.end { return $0.range.end < $1.range.end }
      return $0.order < $1.order
    }
    var accepted: [AcceptedEdit] = []
    accepted.reserveCapacity(edits.count)
    var end = 0
    var cumulativeDelta = 0
    for edit in edits {
      guard edit.range.start >= end else {
        issues.append(TextIssue(.overlap))
        continue
      }
      let replacementUTF16Length = edit.replacement.utf16.count
      let nextDelta = cumulativeDelta + replacementUTF16Length - edit.range.length
      accepted.append(
        AcceptedEdit(
          range: edit.range, replacement: edit.replacement,
          replacementUTF16Length: replacementUTF16Length, deltaBefore: cumulativeDelta,
          deltaAfter: nextDelta))
      cumulativeDelta = nextDelta
      end = edit.range.end
    }

    let inputUTF16 = inputCoordinates.codeUnits()
    var outputUTF16: [UInt16] = []
    outputUTF16.reserveCapacity(inputUTF16.count + cumulativeDelta)
    var previous = 0
    for edit in accepted {
      if edit.range.start > previous {
        outputUTF16.append(contentsOf: inputUTF16[previous..<edit.range.start])
      }
      if !edit.replacement.isEmpty {
        outputUTF16.append(contentsOf: edit.replacement.utf16)
      }
      previous = edit.range.end
    }
    if previous < inputUTF16.count {
      outputUTF16.append(contentsOf: inputUTF16[previous...])
    }
    let output = String(decoding: outputUTF16, as: UTF16.self)

    var runs: [TextRun] = []
    runs.reserveCapacity(selected.count)
    for item in selected {
      let range = TextOffsets(
        Self.remap(item.range.start, trailing: false, accepted: accepted),
        Self.remap(item.range.end, trailing: true, accepted: accepted))
      guard range.length > 0,
        TextCoordinateMap.isScalarBoundary(utf16: range.start, in: outputUTF16),
        TextCoordinateMap.isScalarBoundary(utf16: range.end, in: outputUTF16)
      else {
        continue
      }
      runs.append(TextRun(utf16Range: range, kind: item.entity.kind, target: item.target))
    }
    return RenderedText(
      text: output, sourceRevision: document.textRevision, runs: runs, issues: issues)
  }

  private static func trailingWhitespaceStartUTF16(in text: String, utf16Count: Int) -> Int {
    let whitespace = CharacterSet.whitespacesAndNewlines
    var start = utf16Count
    for scalar in text.unicodeScalars.reversed() {
      guard whitespace.contains(scalar) else { break }
      start -= scalar.utf16.count
    }
    return start
  }

  private static func matchesRawSlice(
    _ rawURL: String, range: TextOffsets, in units: [UInt16]
  ) -> Bool {
    let slice = units[range.start..<range.end]
    if rawURL.utf16.elementsEqual(slice) { return true }
    return String(decoding: slice, as: UTF16.self) == rawURL
  }

  private static func remap(
    _ position: Int, trailing: Bool, accepted: [AcceptedEdit]
  ) -> Int {
    var low = 0
    var high = accepted.count
    while low < high {
      let middle = low + (high - low) / 2
      if accepted[middle].range.end <= position {
        low = middle + 1
      } else {
        high = middle
      }
    }
    guard low < accepted.count else {
      return position + (accepted.last?.deltaAfter ?? 0)
    }
    let edit = accepted[low]
    if position <= edit.range.start {
      return position + edit.deltaBefore
    }
    return edit.range.start + edit.deltaBefore + (trailing ? edit.replacementUTF16Length : 0)
  }
}
