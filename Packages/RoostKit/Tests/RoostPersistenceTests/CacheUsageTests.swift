import Foundation
import Testing

@testable import RoostPersistence

struct CacheUsageTests {
  @Test func aMissingCacheIsEmptyButAFileOrSymlinkRootIsNotAReadableDirectory() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(try storedBytes(under: root) == 0)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appendingPathComponent("not-a-cache-directory")
    try Data([1, 2, 3]).write(to: file)
    #expect(throws: (any Error).self) { try storedBytes(under: file) }
    let link = root.appendingPathComponent("linked-directory")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
    #expect(throws: (any Error).self) { try storedBytes(under: link) }
    #expect(try storedBytes(under: root) >= 3)
  }
}
