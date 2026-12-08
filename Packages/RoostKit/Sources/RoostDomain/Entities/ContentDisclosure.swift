public import RoostIdentity

/// The account's own content declarations on a post, as X's web client reads and writes them.
/// Advertising and AI are independent; X sent one, both, or neither.
public struct ContentDisclosure: Sendable, Equatable, Codable {
  /// `advertising_disclosure.is_paid_promotion`.
  public let paidPromotion: Bool
  /// `ai_generated_disclosure.has_ai_generated_media`.
  public let aiGeneratedMedia: Bool
  /// `ai_generated_disclosure.ai_generated_detection_source`, kept raw. `UserDeclared` was
  /// observed for a composer declaration; other or missing values are never presented as one.
  public let aiDetectionSource: String?

  public init(paidPromotion: Bool, aiGeneratedMedia: Bool, aiDetectionSource: String? = nil) {
    self.paidPromotion = paidPromotion
    self.aiGeneratedMedia = aiGeneratedMedia
    self.aiDetectionSource = aiDetectionSource
  }

  public var isEmpty: Bool { !paidPromotion && !aiGeneratedMedia }

  /// The reviewed replacement writes cover author declarations only. Replacing a detected
  /// or unattributed AI object could erase or relabel it, even when only the paid flag changes.
  public var canEditDeclarations: Bool {
    !aiGeneratedMedia || aiDetectionSource == "UserDeclared"
  }

  /// What the timeline and detail rows may say. Detection is never shown as the author's
  /// declaration; a missing source cannot prove who declared it either.
  public enum AILabel: Sendable, Equatable, Codable {
    case declaredByAuthor
    case detected
    case unspecified
  }

  public var aiLabel: AILabel? {
    guard aiGeneratedMedia else { return nil }
    switch aiDetectionSource {
    case "UserDeclared"?: return .declaredByAuthor
    case nil: return .unspecified
    default: return .detected
    }
  }

  public var labels: [Label] {
    var result: [Label] = []
    if let aiLabel { result.append(.ai(aiLabel)) }
    if paidPromotion { result.append(.paidPartnership) }
    return result
  }

  public enum Label: Sendable, Equatable, Codable {
    case ai(AILabel)
    case paidPartnership
  }

  public static func resolved(_ field: FieldInput<ContentDisclosure>) -> ContentDisclosure? {
    switch field {
    case .value(let value): value
    case .null: ContentDisclosure(paidPromotion: false, aiGeneratedMedia: false)
    case .missing: nil
    }
  }
}
