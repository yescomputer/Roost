import CryptoKit
import Foundation
import RoostDomain
import RoostIdentity

/// Small append records; the account overlay is folded only on a content write or journal
/// compaction. Framing detects truncated/corrupt records rather than losing deletion facts.
enum TimelineCacheOverlayChange: Codable, Sendable {
  case ownProfile(UserRecord)
  case relationship(UserRelationship)
  case interaction(TimelineCacheOverlay.Interaction)
  case removal(TimelineCacheOverlay.Removal)
  case deletion(PostIdentity)
  case listUpdate(TimelineCacheOverlay.ListUpdate)
  case listDeletion(String)
  case management(PostIdentity, TimelineCacheOverlay.Management)

  func apply(to overlay: inout TimelineCacheOverlay) {
    switch self {
    case .ownProfile(let value):
      if let old = overlay.ownProfile?.fetchedAt, let new = value.fetchedAt, old > new { return }
      overlay.ownProfile = value
    case .relationship(let value):
      if var old = overlay.relationships[value.user] {
        if let before = old.fetchedAt, let after = value.fetchedAt, before > after { return }
        old.fields.merge(value.fields) { _, new in new }
        old.fetchedAt = value.fetchedAt
        old.revision = value.revision
        overlay.relationships[value.user] = old
      } else {
        overlay.relationships[value.user] = value
      }
    case .interaction(let value):
      overlay.confirm(ConfirmedPostInteraction(action: value.action, projection: value.projection))
    case .removal(let value):
      overlay.removedReposts.formUnion(value.outerPosts)
      overlay.removals[value.original] = value
    case .deletion(let post): overlay.deletedPosts.insert(post)
    case .listUpdate(let value): overlay.listUpdates[value.summary.id] = value
    case .listDeletion(let list):
      overlay.deletedLists.insert(list)
      overlay.listUpdates.removeValue(forKey: list)
    case .management(let post, let value): overlay.management[post] = value
    }
  }
}

struct TimelineCacheOverlayJournalRecord: Codable, Sendable {
  let account: AccountID
  let revision: UInt64
  let change: TimelineCacheOverlayChange

  private enum CodingKeys: String, CodingKey { case formatVersion, account, revision, change }
  init(account: AccountID, revision: UInt64, change: TimelineCacheOverlayChange) {
    self.account = account
    self.revision = revision
    self.change = change
  }
  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    guard
      try container.decode(Int.self, forKey: .formatVersion) == TimelineCacheOverlay.currentFormat
    else { throw CocoaError(.fileReadCorruptFile) }
    account = try container.decode(AccountID.self, forKey: .account)
    revision = try container.decode(UInt64.self, forKey: .revision)
    change = try container.decode(TimelineCacheOverlayChange.self, forKey: .change)
  }
  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(TimelineCacheOverlay.currentFormat, forKey: .formatVersion)
    try container.encode(account, forKey: .account)
    try container.encode(revision, forKey: .revision)
    try container.encode(change, forKey: .change)
  }

  func frame() throws -> Data {
    let payload = try JSONEncoder().encode(self)
    guard let length = UInt32(exactly: payload.count) else { throw TimelineCacheError.oversized }
    var data = Data(capacity: 4 + payload.count + 32)
    data.append(UInt8(truncatingIfNeeded: length >> 24))
    data.append(UInt8(truncatingIfNeeded: length >> 16))
    data.append(UInt8(truncatingIfNeeded: length >> 8))
    data.append(UInt8(truncatingIfNeeded: length))
    data.append(payload)
    data.append(contentsOf: SHA256.hash(data: payload))
    return data
  }

  static func replay(_ data: Data, into overlay: inout TimelineCacheOverlay) throws {
    let decoder = JSONDecoder()
    var offset = data.startIndex
    let end = data.endIndex
    while offset < end {
      let remaining = end - offset
      guard remaining >= 36 else { throw CocoaError(.fileReadCorruptFile) }
      let payloadStart = offset + 4
      let length = data[offset..<payloadStart].reduce(0) { ($0 << 8) | Int($1) }
      guard length > 0, length <= remaining - 36 else {
        throw CocoaError(.fileReadCorruptFile)
      }
      let payloadEnd = payloadStart + length
      let digestEnd = payloadEnd + 32
      let payload = data[payloadStart..<payloadEnd]
      let digest = data[payloadEnd..<digestEnd]
      guard SHA256.hash(data: payload).elementsEqual(digest) else {
        throw CocoaError(.fileReadCorruptFile)
      }
      let record = try decoder.decode(Self.self, from: payload)
      guard record.account == overlay.account else { throw TimelineCacheError.wrongOwner }
      if record.revision > overlay.revision {
        guard overlay.revision < UInt64.max, record.revision == overlay.revision + 1 else {
          throw CocoaError(.fileReadCorruptFile)
        }
        record.change.apply(to: &overlay)
        overlay.revision = record.revision
      }
      offset = digestEnd
    }
    try overlay.validate()
  }

  /// Appends `data` and returns the still-open handle; the caller synchronizes it after leaving
  /// the partition publish lock, so other publishers never wait on this fsync.
  static func append(_ data: Data, to file: URL, maximumBytes: Int) throws -> FileHandle {
    if !FileManager.default.fileExists(atPath: file.path) {
      var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
      #if os(iOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
      #endif
      guard
        FileManager.default.createFile(atPath: file.path, contents: Data(), attributes: attributes)
      else { throw CocoaError(.fileWriteUnknown) }
    }
    let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
    guard values.isRegularFile == true, values.isSymbolicLink != true else {
      throw TimelineCacheError.unsafePath
    }
    let handle = try FileHandle(forWritingTo: file)
    do {
      let original = try handle.seekToEnd()
      guard original <= UInt64(maximumBytes), data.count <= maximumBytes - Int(original) else {
        throw TimelineCacheError.oversized
      }
      do {
        try handle.write(contentsOf: data)
      } catch {
        // A failed append cannot turn an earlier valid journal into a partial confirmed record.
        try? handle.truncate(atOffset: original)
        try? handle.synchronize()
        throw error
      }
    } catch {
      try? handle.close()
      throw error
    }
    return handle
  }

  /// Flushes an appended journal and closes its handle.
  static func synchronize(_ handle: FileHandle) throws {
    defer { try? handle.close() }
    try handle.synchronize()
  }
}
