import RoostDiagnostics
import RoostIdentity
import SwiftData

extension ModelContext {
  /// Every explicit database save uses the same bounded failure event. Each caller still owns
  /// its existing rollback and recovery policy; this wrapper rethrows the original error.
  func saveRecordingFailure() throws {
    do { try save() } catch {
      Diagnostics(category: .persistence).record(
        .persistenceCommitFailed, cause: classifyPersistenceFailure(error), stage: .databaseCommit)
      throw error
    }
  }
}
