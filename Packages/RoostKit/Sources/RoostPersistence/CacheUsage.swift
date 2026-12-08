import Foundation

/// The disk space taken by regular files below `root`, without following symbolic links. A
/// missing directory takes none.
func storedBytes(under root: URL) throws -> Int {
  let manager = FileManager.default
  guard manager.fileExists(atPath: root.path) else { return 0 }
  let rootValues = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
  guard rootValues.isDirectory == true, rootValues.isSymbolicLink != true else {
    throw CocoaError(.fileReadUnknown)
  }
  let keys: [URLResourceKey] = [
    .isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileSizeKey,
  ]
  guard let files = manager.enumerator(at: root, includingPropertiesForKeys: keys) else {
    throw CocoaError(.fileReadUnknown)
  }
  var total = 0
  for case let file as URL in files {
    let values = try file.resourceValues(forKeys: Set(keys))
    guard values.isSymbolicLink != true, values.isRegularFile == true else { continue }
    guard let bytes = values.totalFileAllocatedSize ?? values.fileSize, bytes >= 0 else {
      throw CocoaError(.fileReadUnknown)
    }
    let sum = total.addingReportingOverflow(bytes)
    guard !sum.overflow else { throw CocoaError(.fileReadUnknown) }
    total = sum.partialValue
  }
  return total
}
