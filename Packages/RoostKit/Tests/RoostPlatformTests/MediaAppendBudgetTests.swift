import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostNetworking
import Testing

@testable import RoostLive
@testable import RoostPlatform

struct MediaAppendBudgetTests {
  @Test(arguments: [1, 6, 7])
  func multipartBoundaryUsesOnlyItsReviewedProfileBudget(version: Int) throws {
    let browser = try BrowserProfile(
      userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime)
    let id = try #require(EndpointID(rawValue: "X-MEDIA-01.web.\(version)"))
    let profile = try #require(
      try ReviewedMediaUploadCatalog.profile(
        EndpointRegistry.bundled.reviewed(id), browser: browser))
    let maximum = version == 7 ? 5_000_000 : version == 6 ? 8 * 1024 * 1024 : 4 * 1024 * 1024
    #expect(profile.maximumAppendSourceBytes == maximum)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var source = root.appendingPathComponent("segment")
    try Data(repeating: 0, count: maximum).write(to: source)
    let body = try MultipartFileBody.prepare(
      source: source, directory: root, name: "media",
      filename: "blob", contentType: "application/octet-stream", boundary: "offline-boundary",
      maximumSourceBytes: profile.maximumAppendSourceBytes)
    #expect(body.byteCount > maximum)
    try FileManager.default.removeItem(at: body.file)
    try Data(repeating: 0, count: maximum + 1).write(to: source)
    source.removeAllCachedResourceValues()
    #expect(throws: MultipartFileError.tooLarge) {
      try MultipartFileBody.prepare(
        source: source, directory: root, name: "media",
        filename: "blob", contentType: "application/octet-stream", boundary: "offline-boundary",
        maximumSourceBytes: profile.maximumAppendSourceBytes)
    }
    if version == 1 {
      try Data(repeating: 0, count: 5_000_000).write(to: source)
      source.removeAllCachedResourceValues()
      #expect(throws: MultipartFileError.tooLarge) {
        try MultipartFileBody.prepare(
          source: source, directory: root, name: "media",
          filename: "blob", contentType: "application/octet-stream", boundary: "offline-boundary",
          maximumSourceBytes: profile.maximumAppendSourceBytes)
      }
    }
  }
}
