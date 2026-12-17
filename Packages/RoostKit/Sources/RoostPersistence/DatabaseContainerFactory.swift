import Foundation
import SwiftData

/// CoreData trigger generation can share mutable model metadata across containers.
/// Serialize construction without moving it onto MainActor.
actor DatabaseContainerFactory {
  static let shared = DatabaseContainerFactory()
  static let defaultURL = URL.applicationSupportDirectory.appendingPathComponent(
    "Roost/roost.store")

  func make(url: URL?, inMemory: Bool, onMake: (@Sendable () -> Void)? = nil) throws
    -> ModelContainer
  {
    try Task.checkCancellation()
    onMake?()
    let schema = Schema(RoostSchema.models)
    let configuration: ModelConfiguration
    if inMemory {
      configuration = ModelConfiguration(
        schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
    } else {
      let path = (url ?? Self.defaultURL).standardizedFileURL
      try FileManager.default.createDirectory(
        at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
      #if os(iOS)
        try FileManager.default.setAttributes(
          [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
          ofItemAtPath: path.deletingLastPathComponent().path)
      #endif
      // Copy any legacy Seen/ReadingHistory SwiftData rows into `roost-reading.sqlite` in one
      // atomic transaction BEFORE SwiftData opens the store and drops the removed model tables.
      try RoostReadingDatabase.migrateLegacySwiftDataIfNeeded(storeURL: path)
      configuration = ModelConfiguration(schema: schema, url: path, cloudKitDatabase: .none)
    }
    let container = try autoreleasepool {
      try ModelContainer(for: schema, configurations: [configuration])
    }
    try Task.checkCancellation()
    return container
  }
}
