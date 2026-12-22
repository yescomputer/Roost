public import Foundation

/// A rectangle in the picture as it is shown: the original's upright pixels, turned by
/// `quarterTurns`. Values are normalized so the editor's preview and bounded upload preparation
/// use the same selection.
public struct MediaPhotoCrop: Sendable, Equatable, Codable {
  public let x: Double
  public let y: Double
  public let width: Double
  public let height: Double
  public let sourceWidth: Int
  public let sourceHeight: Int
  public let sourceOrientation: Int
  /// Clockwise quarter turns of the upright original, 1 to 3; nil leaves it as it is.
  public let quarterTurns: Int?

  public init(
    x: Double, y: Double, width: Double, height: Double,
    sourceWidth: Int, sourceHeight: Int, sourceOrientation: Int, quarterTurns: Int = 0
  ) {
    self.x = x
    self.y = y
    self.width = width
    self.height = height
    self.sourceWidth = sourceWidth
    self.sourceHeight = sourceHeight
    self.sourceOrientation = sourceOrientation
    self.quarterTurns = quarterTurns == 0 ? nil : quarterTurns
  }

  public var isValid: Bool {
    [x, y, width, height].allSatisfy(\.isFinite)
      && x >= 0 && y >= 0 && width > 0 && height > 0
      && x + width <= 1 && y + height <= 1
      && sourceWidth > 0 && sourceHeight > 0 && (1...8).contains(sourceOrientation)
      && (1...3).contains(quarterTurns ?? 1)
  }
}

/// Exact rational media time; neither floating point seconds nor screen positions are saved.
public struct MediaEditTime: Sendable, Equatable, Codable {
  public let value: Int64
  public let timescale: Int32
  public init(value: Int64, timescale: Int32) {
    self.value = value
    self.timescale = timescale
  }
  public var seconds: Double { Double(value) / Double(timescale) }
  public var isValid: Bool { value >= 0 && timescale > 0 && seconds.isFinite && seconds <= 600 }
}

public struct MediaVideoTrim: Sendable, Equatable, Codable {
  public let start: MediaEditTime
  public let end: MediaEditTime
  public init(start: MediaEditTime, end: MediaEditTime) {
    self.start = start
    self.end = end
  }
  public var isValid: Bool { start.isValid && end.isValid && end.seconds > start.seconds }
}

/// Source bytes remain immutable. Every accepted edit has a new revision and invalidates the
/// attachment's upload; a later edit always starts from this same original, not an export.
public struct DraftMediaEdit: Sendable, Equatable, Codable {
  public enum Operation: Sendable, Equatable, Codable {
    case photoCrop(MediaPhotoCrop)
    case videoTrim(MediaVideoTrim)
  }
  public let revision: UUID
  public let sourceSHA256: String
  public let operation: Operation
  public init(revision: UUID = UUID(), sourceSHA256: String, operation: Operation) {
    self.revision = revision
    self.sourceSHA256 = sourceSHA256
    self.operation = operation
  }
  public func isValid(for contentType: String?) -> Bool {
    guard sourceSHA256.count == 64,
      sourceSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { return false }
    return switch operation {
    case .photoCrop(let crop):
      crop.isValid
        && ["image/png", "image/jpeg", "image/heic", "image/heif"].contains(contentType ?? "")
    case .videoTrim(let trim):
      trim.isValid && ["video/mp4", "video/quicktime"].contains(contentType ?? "")
    }
  }
}
