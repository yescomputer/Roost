import Foundation
import SwiftData

/// Search metadata has its own schema and lifecycle; it never contains credentials or cursors.
@Model
final class SearchTokenRecord {
  #Unique<SearchTokenRecord>([\.recordID], [\.accountKey, \.kind, \.term, \.resultContext])
  #Index<SearchTokenRecord>([\.accountKey])
  var recordID: UUID
  var accountKey: String
  var kind: String
  var term: String
  var resultContext: String
  var formatVersion: Int
  var useOrder: Int64
  var lastUsedAt: Date
  init(accountKey: String, term: String, resultContext: String, useOrder: Int64, now: Date) {
    recordID = UUID()
    self.accountKey = accountKey
    kind = "recentQuery"
    self.term = term
    self.resultContext = resultContext
    formatVersion = 1
    self.useOrder = useOrder
    lastUsedAt = now
  }
}
