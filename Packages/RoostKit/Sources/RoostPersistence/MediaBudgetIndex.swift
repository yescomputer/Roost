/// An in-memory summary of committed references; one bootstrap scan, then incremental changes.
struct MediaBlobIdentity: Hashable, Sendable {
  let namespace: String
  let hash: String
}
struct MediaBudgetIndex: Sendable {
  private struct Reference: Sendable {
    let bytes: Int64
    var count: Int
  }
  private var references: [MediaBlobIdentity: Reference] = [:]
  private(set) var bytes: Int64 = 0
  private(set) var count = 0
  func contains(_ blob: MediaBlobIdentity) -> Bool {
    references[blob] != nil
  }
  mutating func reserveCapacity(_ minimumCapacity: Int) {
    references.reserveCapacity(minimumCapacity)
  }
  mutating func insert(_ blob: MediaBlobIdentity, bytes size: Int64) throws {
    guard size >= 0, count < Int.max else { throw MediaCacheError.corruptIndex }
    if var old = references[blob] {
      guard old.bytes == size, old.count < Int.max else { throw MediaCacheError.corruptIndex }
      old.count += 1
      references[blob] = old
    } else {
      let total = bytes.addingReportingOverflow(size)
      guard !total.overflow else { throw MediaCacheError.corruptIndex }
      bytes = total.partialValue
      references[blob] = Reference(bytes: size, count: 1)
    }
    count += 1
  }
  /// True when the final reference was removed and its bytes can be retired.
  mutating func remove(_ blob: MediaBlobIdentity) throws -> Bool {
    guard var old = references[blob], old.count > 0, count > 0 else {
      throw MediaCacheError.corruptIndex
    }
    count -= 1
    old.count -= 1
    if old.count == 0 {
      references.removeValue(forKey: blob)
      bytes -= old.bytes
      return true
    }
    references[blob] = old
    return false
  }
}
