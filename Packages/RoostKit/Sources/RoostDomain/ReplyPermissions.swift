public import RoostIdentity

public struct PostManagementTarget: Sendable, Hashable, Identifiable {
  public var id: Self { self }
  public let owner: AccountRef
  public let post: PostIdentity
  public init(owner: AccountRef, post: PostIdentity) {
    self.owner = owner
    self.post = post
  }
}

/// The five audiences X's composer offers, in its display order.
public enum ReplyPermission: String, Sendable, Codable, CaseIterable, Identifiable {
  case everyone
  case following
  case network
  case mentioned
  case verified
  public var id: String { rawValue }

  public var control: ReplyControl {
    switch self {
    case .everyone: .everyone
    case .following: .accountsYouFollow
    case .network: .network
    case .mentioned: .mentionedOnly
    case .verified: .verified
    }
  }

  public init?(control: ReplyControl) {
    switch control {
    case .everyone: self = .everyone
    case .accountsYouFollow: self = .following
    case .network: self = .network
    case .mentionedOnly: self = .mentioned
    case .verified: self = .verified
    case .unsupported, .unavailable: return nil
    }
  }

  /// Creation omits `conversation_control` for Everyone and sends `{mode}` otherwise.
  public var creationMode: String? { control.wireMode }
}

public enum PostManagementError: Error, Sendable, Equatable {
  case unavailable
  case unconfirmed
  /// X refused the change; the business code is kept for an explicit message.
  case refused(Int?)
  /// The write may have reached X; only a fresh read can say what happened.
  case unknown
  /// The request did not reach X (connection, local scheduling)
  case network

  public var failure: PostManagementFailure {
    switch self {
    case .unavailable: .unavailable
    case .unconfirmed, .unknown: .unknown
    case .refused(let code): .refused(code)
    case .network: .network
    }
  }
}

/// What the UI may say after a failed management attempt. It never turns a refusal or an
/// unknown result into a success.
public enum PostManagementFailure: Sendable, Equatable {
  case unavailable
  case refused(Int?)
  case unknown
  case network
}

public struct ReplyPermissionSnapshot: Sendable, Equatable {
  public let target: PostManagementTarget
  public let control: ReplyControl
  public let canChange: Bool
  public init(target: PostManagementTarget, control: ReplyControl, canChange: Bool) {
    self.target = target
    self.control = control
    self.canChange = canChange
  }
}

public protocol ReplyPermissionManaging: Sendable {
  func refresh(_ target: PostManagementTarget) async throws -> ReplyPermissionSnapshot
  func change(_ desired: ReplyPermission, target: PostManagementTarget) async throws
    -> ReplyPermissionSnapshot
}

/// Only the account's own post may be changed. The identity is checked again by the caller
/// against the freshest detail before any write is counted.
public struct DisclosureSnapshot: Sendable, Equatable {
  public let target: PostManagementTarget
  public let disclosure: ContentDisclosure
  public init(target: PostManagementTarget, disclosure: ContentDisclosure) {
    self.target = target
    self.disclosure = disclosure
  }
}

public protocol ContentDisclosureManaging: Sendable {
  func refreshDisclosure(_ target: PostManagementTarget) async throws -> DisclosureSnapshot
  /// Adds or removes declarations as one write. X has no per-kind delete: removing the last
  /// declaration uses DeleteContentDisclosure, while removing one of two re-sends the rest.
  func changeDisclosure(_ desired: ContentDisclosure, target: PostManagementTarget) async throws
    -> DisclosureSnapshot
}

/// The saved intent of a creation with options, checked against one fresh focal detail. Kept
/// apart from the Debug probe so an offline test can exercise the same decision.
public enum PostOptionIntent {
  public static func matches(
    replyControl: ReplyControl, disclosure: FieldInput<ContentDisclosure>,
    contentWarningVisible: Bool, options: DraftPostOptions,
    warnings: [MediaSensitiveWarning]
  ) -> Bool {
    let audience = replyControl == options.reply.control
    let read: ContentDisclosure
    switch disclosure {
    case .value(let value): read = value
    case .null: read = ContentDisclosure(paidPromotion: false, aiGeneratedMedia: false)
    case .missing: return false
    }
    let declarations =
      read.paidPromotion == options.paidPartnership
      && read.aiGeneratedMedia == options.madeWithAI
    let warning = contentWarningVisible == !warnings.isEmpty
    return audience && declarations && warning
  }

  /// A probe may call a creation confirmed only when the fresh detail matched. The outcome
  /// string is kept here so the decision is testable without a device.
  public static func creationOutcome(matched: Bool, cleaned: Bool) -> String {
    matched
      ? (cleaned ? "confirmedAndCleaned" : "confirmed")
      : (cleaned ? "mismatchAndCleaned" : "mismatch")
  }

  public static func matches(
    _ detail: ThreadPostDetail, options: DraftPostOptions, warnings: [MediaSensitiveWarning]
  ) -> Bool {
    matches(
      replyControl: detail.replyControl, disclosure: detail.disclosure,
      contentWarningVisible: detail.contentWarningVisible, options: options, warnings: warnings)
  }
}
