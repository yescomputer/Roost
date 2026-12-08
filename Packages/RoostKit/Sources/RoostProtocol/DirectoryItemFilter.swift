import RoostDomain

/// Leaves out the results of a directory page that do not belong in it, keeping the rest.
/// Cursors and unrecognized items pass through; an unrecognized instruction is dropped. A page
/// that offered results but kept none answers another request.
struct DirectoryItemFilter {
  private(set) var offered = 0
  private(set) var rejected = 0
  let belongs: (TimelineItemContent) -> Bool

  var rejectedEverything: Bool { offered > 0 && rejected == offered }

  mutating func keep(_ instructions: [TimelineInstruction]) -> [TimelineInstruction] {
    instructions.compactMap { instruction in
      switch instruction {
      case .add(let entries): return .add(entries.compactMap { keep($0) })
      case .replace(let id, let entry): return keep(entry).map { .replace(id, $0) }
      case .pin(let entry): return keep(entry).map { .pin($0) }
      case .addToModule(let id, let items, let prepend):
        return .addToModule(id, items.filter { accepts($0.content) }, prepend: prepend)
      case .unknown: return nil
      default: return instruction
      }
    }
  }

  private mutating func keep(_ entry: TimelineEntry) -> TimelineEntry? {
    var entry = entry
    switch entry.content {
    case .item(let item): return accepts(item) ? entry : nil
    case .module(let items):
      let remaining = items.filter { accepts($0.content) }
      guard !remaining.isEmpty else { return nil }
      entry.content = .module(remaining)
      return entry
    }
  }

  private mutating func accepts(_ item: TimelineItemContent) -> Bool {
    switch item {
    case .cursor, .unknown: return true
    default:
      offered += 1
      guard belongs(item) else {
        rejected += 1
        return false
      }
      return true
    }
  }
}
