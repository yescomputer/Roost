import Foundation
import RoostDomain
import RoostIdentity

/// The atomic snapshot replacement changes its file identity. A sidecar from a previous
/// content write must never restore an old viewport onto a new page, even for equal-size data.
struct TimelineViewportFile: Codable {
  struct ContentIdentity: Codable, Equatable {
    let fileNumber: UInt64
    let bytes: Int
    let modifiedAt: Date

    init(_ snapshot: URL, maximumBytes: Int) throws {
      let attributes = try FileManager.default.attributesOfItem(atPath: snapshot.path)
      guard attributes[.type] as? FileAttributeType == .typeRegular,
        let number = attributes[.systemFileNumber] as? NSNumber,
        let size = attributes[.size] as? NSNumber,
        let date = attributes[.modificationDate] as? Date,
        size.intValue >= 0, size.intValue <= maximumBytes
      else { throw TimelineCacheError.unsafePath }
      fileNumber = number.uint64Value
      bytes = size.intValue
      modifiedAt = date
    }
  }
  let formatVersion: Int
  let query: QueryIdentity
  let content: ContentIdentity
  let anchor: ViewportAnchor?
  static let currentFormat = 2
  static let maximumBytes = 8192
  static func location(_ snapshot: URL) -> URL {
    snapshot.deletingPathExtension().appendingPathExtension("viewport")
  }
}
