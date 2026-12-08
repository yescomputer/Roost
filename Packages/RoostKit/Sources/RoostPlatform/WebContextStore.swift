public import Foundation

/// A WebKit identifier alone does not establish which Roost storage namespace owns it.
public enum WebContextCleanupPolicy {
  public static func ownsAllStores(hasIsolatedNamespace: Bool) -> Bool {
    #if DEBUG
      // A normal Debug launch shares WebKit's identifier list with persistent test sessions.
      // Its own database cannot establish that an unreferenced store is truly an orphan.
      false
    #else
      !hasIsolatedNamespace
    #endif
  }
}

@MainActor
public protocol WebContextStore {
  func remove(_ contextID: UUID) async throws
  func identifiers() async -> [UUID]
}

public enum WebContextError: Error, Sendable { case stillPresent }
