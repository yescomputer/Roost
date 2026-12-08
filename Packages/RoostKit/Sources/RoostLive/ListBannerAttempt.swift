import CryptoKit
import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import Synchronization

final class ListBannerAttempt: Sendable {
  struct State {
    var receipt: ListBannerReceipt
    var claimed = false
    var persistenceFailed = false
  }
  private let state: Mutex<State>
  let owner: AccountRef
  let journal: ListBannerJournal
  init(listID: String, action: ListBannerAction, owner: AccountRef, journal: ListBannerJournal) {
    self.owner = owner
    self.journal = journal
    state = Mutex(State(receipt: ListBannerReceipt(listID: listID, action: action)))
  }
  var receipt: ListBannerReceipt { state.withLock { $0.receipt } }
  func claim() throws {
    try state.withLock { state in
      guard !state.claimed else { return }
      try journal.claim(state.receipt, owner: owner)
      state.claimed = true
    }
  }
  func uploaded(_ mediaID: String) throws {
    try update { $0.mediaID = mediaID }
  }
  func stageTemporary(_ data: Data) throws -> URL {
    let temporary = ListBannerReceipt.Temporary(
      name: UUID(), sha256: SHA256.hash(data: data).lowercaseHex)
    try update { $0.temporaryFiles.append(temporary) }
    let file = try journal.temporaryURL(temporary, receipt: receipt, owner: owner)
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    try data.write(to: file, options: [.withoutOverwriting, .completeFileProtection])
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    return file
  }
  func cleanupTemporary() throws {
    try state.withLock { state in
      guard state.claimed else { return }
      state.receipt = try journal.cleanupTemporary(state.receipt, owner: owner)
    }
  }
  func prepareWrite() throws {
    try claim()
    try update { $0.writePrepared = true }
  }
  func markUploadDispatch() { mark { $0.uploadDispatched = true } }
  func markWriteDispatch(observations: RequestObservationClock) {
    do {
      let fence = try observations.begin(owner)
      mark {
        $0.writeDispatched = true
        $0.writeFence = .init(
          clock: fence.clock, sessionGeneration: fence.owner.sessionGeneration,
          sequence: fence.sequence)
      }
    } catch {
      mark { $0.writeDispatched = true }
      state.withLock { $0.persistenceFailed = true }
    }
  }
  func checkPersistence() throws {
    guard !state.withLock({ $0.persistenceFailed }) else { throw ListBannerError.persistence }
  }
  func requireReconciliation(observations: RequestObservationClock) throws {
    let fence = try observations.begin(owner)
    try update {
      $0.recoveryFence = .init(
        clock: fence.clock, sessionGeneration: fence.owner.sessionGeneration,
        sequence: fence.sequence)
    }
  }
  private func update(_ change: (inout ListBannerReceipt) -> Void) throws {
    try state.withLock { state in
      guard state.claimed, !state.persistenceFailed else { throw ListBannerError.persistence }
      var next = state.receipt
      change(&next)
      try journal.update(next, owner: owner)
      state.receipt = next
    }
  }
  private func mark(_ change: (inout ListBannerReceipt) -> Void) {
    state.withLock { state in
      change(&state.receipt)
      do { try journal.update(state.receipt, owner: owner) } catch {
        state.persistenceFailed = true
      }
    }
  }
  func releaseIfUndispatched() throws {
    try cleanupTemporary()
    let snapshot = state.withLock { $0 }
    if snapshot.claimed, !snapshot.receipt.uploadDispatched, !snapshot.receipt.writeDispatched {
      try journal.finish(snapshot.receipt, owner: owner)
    }
  }
}
