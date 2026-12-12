public import Foundation
public import RoostIdentity
import RoostText

public enum UnsentOperation: Sendable, Equatable, Codable {
  case createDraft
  case editDraft(String)
  case deleteDrafts([String])
  case deletePublishedDraft(String)
  case createScheduled(Int64)
  case editScheduled(String, Int64)
  case deleteScheduled(String)
  case publishDraft(String)
  public var kind: UnsentKind {
    switch self {
    case .createScheduled, .editScheduled, .deleteScheduled: .scheduled
    default: .draft
    }
  }
  public var isCreate: Bool {
    switch self {
    case .createDraft, .createScheduled: true
    default: false
    }
  }
  public var isDelete: Bool {
    switch self {
    case .deleteDrafts, .deletePublishedDraft, .deleteScheduled: true
    default: false
    }
  }
  public var targetIDs: [String] {
    switch self {
    case .editDraft(let id), .deletePublishedDraft(let id), .deleteScheduled(let id),
      .publishDraft(let id):
      [id]
    case .editScheduled(let id, _): [id]
    case .deleteDrafts(let ids): ids
    default: []
    }
  }
  public var executeAtSeconds: Int64? {
    switch self {
    case .createScheduled(let seconds), .editScheduled(_, let seconds): seconds
    default: nil
    }
  }
}

public enum UnsentPhase: String, Sendable, Equatable, Codable {
  case ready, pending, acknowledged, unknown, confirmed, published
}

/// Kept in the same durable draft row as CE-03, so competing Post/Save to X/Schedule entry
/// points share one atomic claim. The full intent and the create's baseline survive a restart.
public struct UnsentPublication: Sendable, Equatable, Codable, Identifiable {
  public let id: UUID
  public let owner: AccountRef
  public let draftID: UUID
  public let operation: UnsentOperation
  public let content: UnsentContent
  public let targets: [UnsentPost]
  public let baselineIDs: Set<String>?
  public let auxiliary: Bool
  public var phase: UnsentPhase
  public var dispatched: Bool
  public var remoteID: String?
  public var publishedPost: PostIdentity?
  public var cleanupAttempted: Bool
  public var cleanupDispatched: Bool
  public var cleanupRefusalCodes: [Int]
  public var cleanupFiles: [DraftAttachment]?
  public var confirmedDeleted: Set<String>
  public init(
    id: UUID = UUID(), owner: AccountRef, draftID: UUID, operation: UnsentOperation,
    content: UnsentContent, baselineIDs: Set<String>?, auxiliary: Bool = false,
    targets: [UnsentPost] = []
  ) {
    self.id = id
    self.owner = owner
    self.draftID = draftID
    self.operation = operation
    self.content = content
    self.targets = targets
    self.baselineIDs = baselineIDs
    self.auxiliary = auxiliary
    phase = .pending
    dispatched = false
    remoteID = nil
    publishedPost = nil
    cleanupAttempted = false
    cleanupDispatched = false
    cleanupRefusalCodes = []
    cleanupFiles = nil
    confirmedDeleted = []
  }
  public var locksSending: Bool { phase != .ready }
}

public enum UnsentEligibility: String, Sendable, Equatable, Codable {
  case supported, poll, mediaIntent, replyAudience, mediaMetadata, unsupportedTarget, incomplete,
    scheduleTarget

  public static func local(_ draft: Draft, scheduled: Bool) -> Self {
    guard draft.unsent == nil || (draft.unsent?.phase == .ready && draft.unsent?.auxiliary == false)
    else { return .incomplete }
    guard draft.poll == nil else { return .poll }
    guard draft.creationIntent == .plain,
      !draft.hasUnsupportedMediaIntents
    else {
      return .mediaIntent
    }
    guard draft.options.reply == .everyone else { return .replyAudience }
    guard
      draft.attachments.allSatisfy({ attachment in
        attachment.altText?.isEmpty != false && attachment.sensitiveWarnings.isEmpty
          && attachment.tags.isEmpty
          && attachment.edit == nil
          && ["image/png", "image/jpeg"].contains(attachment.contentType ?? "")
      })
    else { return .mediaMetadata }
    if scheduled {
      guard draft.target == .newPost else { return .scheduleTarget }
    } else {
      switch draft.target {
      case .newPost, .reply, .quote: break
      default: return .unsupportedTarget
      }
    }
    return .supported
  }
  public static func content(_ content: UnsentContent, scheduled: Bool) -> Self {
    Self.content(content, scheduled: scheduled) { _, text in
      PostLength.remaining(text)
    }
  }

  /// Evaluates unsent content eligibility using a caller-supplied per-part length counter
  /// (`nil` for the root post, or the zero-based thread part index) so editors can share
  /// memoized counts without duplicating eligibility rules.
  package static func content(
    _ content: UnsentContent,
    scheduled: Bool,
    remaining: (_ threadPartIndex: Int?, _ text: String) -> Int
  ) -> Self {
    guard content.isRestorable, let text = content.text, let parts = content.thread,
      content.hasMedia || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      remaining(nil, text) >= 0,
      parts.indices.allSatisfy({ index in
        let part = parts[index]
        guard let text = part["status"]?.stringValue else { return false }
        return (!text.isEmpty || part["media_ids"] != .array([]))
          && remaining(index, text) >= 0
      })
    else { return .incomplete }
    if scheduled, content.replyTo != nil || content.quoteURL != nil { return .scheduleTarget }
    return .supported
  }
}

public enum ScheduleTimeError: Error, Sendable { case invalid, past, tooFar }
public enum ScheduleTime {
  public static func range(now: Date, calendar: Calendar = .current) -> ClosedRange<Date> {
    now...(calendar.date(byAdding: .month, value: 18, to: now) ?? now)
  }
  public static func seconds(_ date: Date, now: Date, calendar: Calendar = .current) throws -> Int64
  {
    let time = date.timeIntervalSince1970.rounded(.down)
    guard time.isFinite, time >= 0, time < Double(Int64.max) else {
      throw ScheduleTimeError.invalid
    }
    guard time > now.timeIntervalSince1970 else { throw ScheduleTimeError.past }
    guard date <= range(now: now, calendar: calendar).upperBound else {
      throw ScheduleTimeError.tooFar
    }
    return Int64(time)
  }
  public static func zoneDescription(
    for date: Date, timeZone: TimeZone = .current, locale: Locale = .current
  ) -> String {
    let offset = timeZone.secondsFromGMT(for: date)
    let sign = offset >= 0 ? "+" : "−"
    let minutes = abs(offset) / 60
    let name =
      timeZone.localizedName(
        for: timeZone.isDaylightSavingTime(for: date) ? .daylightSaving : .standard, locale: locale)
      ?? timeZone.identifier
    let hours = (minutes / 60).zeroPadded(toWidth: 2)
    let remainder = (minutes % 60).zeroPadded(toWidth: 2)
    return "\(name) (UTC\(sign)\(hours):\(remainder))"
  }
}
