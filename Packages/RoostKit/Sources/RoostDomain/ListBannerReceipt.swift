public import Foundation

public enum ListBannerAction: String, Codable, Sendable { case set, remove }
public enum ListBannerError: Error, Sendable {
  case unavailable, pending, corrupt, persistence, invalidImage, processing
}

/// Upload and final mutation have separate, durable evidence. A cold process never resends it.
public struct ListBannerReceipt: Codable, Sendable, Equatable {
  public let operation: UUID
  public let listID: String
  public let action: ListBannerAction
  public var uploadDispatched: Bool
  public var mediaID: String?
  public var writePrepared: Bool
  public struct Temporary: Codable, Sendable, Equatable {
    public let name: UUID
    public let sha256: String
    public init(name: UUID, sha256: String) {
      self.name = name
      self.sha256 = sha256
    }
  }
  public var temporaryFiles: [Temporary] = []
  public var writeDispatched: Bool
  public var writeFence: DispatchFence?
  public var recoveryFence: DispatchFence?
  public init(operation: UUID = UUID(), listID: String, action: ListBannerAction) {
    self.operation = operation
    self.listID = listID
    self.action = action
    uploadDispatched = false
    mediaID = nil
    writePrepared = false
    writeDispatched = false
  }
  private enum CodingKeys: String, CodingKey {
    case operation, listID, action, uploadDispatched, mediaID, writePrepared, writeDispatched,
      temporaryFiles, writeFence, recoveryFence
  }
  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    operation = try c.decode(UUID.self, forKey: .operation)
    listID = try c.decode(String.self, forKey: .listID)
    action = try c.decode(ListBannerAction.self, forKey: .action)
    uploadDispatched = try c.decode(Bool.self, forKey: .uploadDispatched)
    mediaID = try c.decodeIfPresent(String.self, forKey: .mediaID)
    writePrepared = try c.decode(Bool.self, forKey: .writePrepared)
    writeDispatched = try c.decode(Bool.self, forKey: .writeDispatched)
    temporaryFiles = try c.decode([Temporary].self, forKey: .temporaryFiles)
    writeFence =
      c.contains(.writeFence) ? try c.decode(DispatchFence.self, forKey: .writeFence) : nil
    recoveryFence =
      c.contains(.recoveryFence) ? try c.decode(DispatchFence.self, forKey: .recoveryFence) : nil
  }
  public var valid: Bool {
    !listID.isEmpty && listID.utf8.count <= 1024
      && (mediaID.map { !$0.isEmpty && $0.utf8.count <= 1024 } ?? true)
      && temporaryFiles.count <= 32 && Set(temporaryFiles.map(\.name)).count == temporaryFiles.count
      && temporaryFiles.allSatisfy {
        $0.sha256.utf8.count == 64
          && $0.sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
      }
      && (!writeDispatched || writePrepared)
      && (writeFence.map { writeDispatched && $0.sequence > 0 } ?? true)
      && (recoveryFence.map { $0.sequence > 0 } ?? true)
      && (action == .set || (!uploadDispatched && mediaID == nil))
      && (action == .remove || !writePrepared || mediaID != nil)
  }
}
