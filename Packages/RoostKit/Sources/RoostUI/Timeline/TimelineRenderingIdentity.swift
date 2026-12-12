import RoostIdentity

nonisolated enum TimelineRowRenderingIdentity: Sendable, Hashable {
  case entry(EntryIdentity)
  case focal(QueryIdentity, AccountRef)

  /// The scroll view compares and hashes these for every row. Rows of one page share their
  /// query, so the entry ID decides first and the query is compared only on a match.
  static func == (lhs: Self, rhs: Self) -> Bool {
    switch (lhs, rhs) {
    case (.entry(let left), .entry(let right)):
      left.entryID == right.entryID && left.query == right.query
    case (.focal(let leftQuery, let leftAccount), .focal(let rightQuery, let rightAccount)):
      leftAccount == rightAccount && leftQuery == rightQuery
    default: false
    }
  }
  /// Hashes a subset of what `==` compares, so equal values still hash alike.
  func hash(into hasher: inout Hasher) {
    switch self {
    case .entry(let entry):
      hasher.combine(0)
      hasher.combine(entry.entryID)
    case .focal(let query, let account):
      hasher.combine(1)
      hasher.combine(query.owner)
      hasher.combine(account)
    }
  }
}
nonisolated enum TimelineChildRenderingIdentity: Sendable, Hashable {
  case child(String)
  case focal
}
nonisolated struct TimelineRenderingChild: Sendable, Equatable, Identifiable {
  let id: TimelineChildRenderingIdentity
  let index: Int
  let child: TimelineChildRow
  let occurrence: OccurrenceIdentity?
}
nonisolated struct TimelineRenderingChildren: RandomAccessCollection, Sendable, Equatable {
  let row: TimelineEntryRow

  var startIndex: Int { row.children.startIndex }
  var endIndex: Int { row.children.endIndex }

  subscript(position: Int) -> TimelineRenderingChild {
    let child = row.children[position]
    let id: TimelineChildRenderingIdentity =
      row.focalChildID == child.id ? .focal : .child(child.id)
    return TimelineRenderingChild(
      id: id, index: position, child: child, occurrence: row.occurrence(forChildAt: position))
  }
}
nonisolated extension TimelineEntryRow {
  var renderingIdentity: TimelineRowRenderingIdentity {
    if let focalChildID, let child = children.first(where: { $0.id == focalChildID }),
      case .post(let post) = child.content
    {
      return .focal(id.query, post.owner)
    }
    return .entry(id)
  }
  var renderingChildren: TimelineRenderingChildren {
    TimelineRenderingChildren(row: self)
  }
}
