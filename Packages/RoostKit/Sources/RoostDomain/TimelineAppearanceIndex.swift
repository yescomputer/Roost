public import RoostIdentity

private enum AppearanceIndexStep { case indexedEntry, indexedChild, lookup }

#if DEBUG
  /// Closed, value-free counters for measuring the actual production projection traversal.
  public enum TimelineProjectionWork {
    public enum Step: Sendable, Hashable {
      case indexedEntry, indexedChild, lookup, projectedEntry, filterRuleMatch
    }
    @TaskLocal public static var record: (@Sendable (Step) -> Void)?
  }

  package func recordProjectedEntry() {
    TimelineProjectionWork.record?(.projectedEntry)
  }

  public func recordFilterRuleMatchWork() {
    TimelineProjectionWork.record?(.filterRuleMatch)
  }

  private func recordAppearanceIndex(_ step: AppearanceIndexStep) {
    switch step {
    case .indexedEntry: TimelineProjectionWork.record?(.indexedEntry)
    case .indexedChild: TimelineProjectionWork.record?(.indexedChild)
    case .lookup: TimelineProjectionWork.record?(.lookup)
    }
  }
#else
  @inlinable package func recordProjectedEntry() {}
  public func recordFilterRuleMatchWork() {}
  private func recordAppearanceIndex(_ step: AppearanceIndexStep) {}
#endif

/// One index for a projection. Post IDs and sort keys do not identify a placement; the
/// entry ID and optional module-child ID do. Duplicate IDs retain the first placement.
public struct TimelineAppearanceIndex: Sendable {
  private enum Entry: Sendable {
    case item(TimelineItemContent)
    case module([String: TimelineItemContent])
  }
  private var entries: [EntryIdentity: Entry] = [:]
  package private(set) var hasDuplicateEntryIDs = false
  public init(entries: some Sequence<TimelineEntry>) {
    for entry in entries {
      recordAppearanceIndex(.indexedEntry)
      guard self.entries[entry.id] == nil else {
        hasDuplicateEntryIDs = true
        continue
      }
      switch entry.content {
      case .item(let item): self.entries[entry.id] = .item(item)
      case .module(let children):
        var items: [String: TimelineItemContent] = [:]
        items.reserveCapacity(children.count)
        for child in children {
          recordAppearanceIndex(.indexedChild)
          if items[child.id] == nil { items[child.id] = child.content }
        }
        self.entries[entry.id] = .module(items)
      }
    }
  }
  public func item(at occurrence: OccurrenceIdentity) -> TimelineItemContent? {
    recordAppearanceIndex(.lookup)
    switch entries[occurrence.entry] {
    case .item(let value): return occurrence.childID == nil ? value : nil
    case .module(let children): return occurrence.childID.flatMap { children[$0] }
    case nil: return nil
    }
  }
}
