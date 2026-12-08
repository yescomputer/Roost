public import Foundation
public import RoostIdentity

public enum UnsentKind: String, Sendable, Codable, CaseIterable { case draft, scheduled }

/// X's saved request, including presence information. Unknown fields remain visible and make
/// editing unavailable; a partial object never becomes an empty, publishable post.
public struct UnsentContent: Sendable, Equatable, Codable {
  public var unresolvedFields: Set<String>?
  public var fields: [String: JSONValue]
  public init(fields: [String: JSONValue]) { self.fields = fields }
  public static func text(
    _ text: String, replyTo: String? = nil, quoteURL: String? = nil,
    madeWithAI: Bool = false, paidPartnership: Bool = false, thread: [String] = []
  ) -> Self {
    var fields: [String: JSONValue] = [
      "status": .string(text), "media_ids": .array([]),
      "auto_populate_reply_metadata": .bool(replyTo != nil), "exclude_reply_user_ids": .array([]),
      "thread_tweets": .array(
        thread.map { .object(["status": .string($0), "media_ids": .array([])]) }),
    ]
    if let replyTo { fields["in_reply_to_status_id"] = .string(replyTo) }
    if let quoteURL { fields["attachment_url"] = .string(quoteURL) }
    var disclosures: [String: JSONValue] = [:]
    if madeWithAI {
      disclosures["ai_generated_disclosure"] = .object([
        "has_ai_generated_media": .bool(true),
        "ai_generated_detection_source": .string("UserDeclared"),
      ])
    }
    if paidPartnership {
      disclosures["advertising_disclosure"] = .object(["is_paid_promotion": .bool(true)])
    }
    if !disclosures.isEmpty { fields["content_disclosure_options"] = .object(disclosures) }
    return Self(fields: fields)
  }
  public func preservingKnownFields(from previous: Self) -> Self {
    var missing = unresolvedFields ?? []
    func merge(_ old: [String: JSONValue], _ new: [String: JSONValue], path: String) -> [String:
      JSONValue]
    {
      var result = new
      for (key, value) in old {
        let field = path + key
        if let current = new[key] {
          if let a = value.objectValue, let b = current.objectValue {
            result[key] = .object(merge(a, b, path: field + "."))
          }
        } else {
          result[key] = value
          missing.insert(field)
        }
      }
      return result
    }
    var merged = Self(fields: merge(previous.fields, fields, path: ""))
    merged.unresolvedFields = missing.isEmpty ? unresolvedFields : missing
    return merged
  }
  public var text: String? { fields["status"]?.stringValue }
  public var mediaIDs: [String]? { Self.strings(fields["media_ids"]) }
  public var thread: [[String: JSONValue]]? {
    guard let values = fields["thread_tweets"]?.arrayValue else { return nil }
    let objects = values.compactMap(\.objectValue)
    return objects.count == values.count ? objects : nil
  }
  public var hasMedia: Bool {
    mediaIDs?.isEmpty == false
      || thread?.contains { Self.strings($0["media_ids"])?.isEmpty == false } == true
  }
  public var hasUnknownMedia: Bool {
    mediaIDs == nil || thread == nil
      || thread?.contains { Self.strings($0["media_ids"]) == nil } == true
  }
  public var replyTo: String? { fields["in_reply_to_status_id"]?.stringValue }
  public var quoteURL: String? { fields["attachment_url"]?.stringValue }
  public var madeWithAI: Bool {
    fields["content_disclosure_options"]?.at(["ai_generated_disclosure", "has_ai_generated_media"])?
      .boolValue == true
  }
  public var paidPartnership: Bool {
    fields["content_disclosure_options"]?.at(["advertising_disclosure", "is_paid_promotion"])?
      .boolValue == true
  }
  public var isRestorable: Bool {
    guard unresolvedFields?.isEmpty != false, text != nil, let mediaIDs, let thread,
      Set(fields.keys).isSubset(of: [
        "status", "media_ids", "thread_tweets", "auto_populate_reply_metadata",
        "exclude_reply_user_ids", "in_reply_to_status_id", "attachment_url",
        "content_disclosure_options",
      ]),
      fields["auto_populate_reply_metadata"]?.boolValue != nil,
      let excluded = Self.strings(fields["exclude_reply_user_ids"]), excluded.isEmpty,
      Set(mediaIDs).count == mediaIDs.count,
      mediaIDs.allSatisfy(Self.validID), thread.count <= 24
    else { return false }
    for part in thread {
      guard Set(part.keys) == ["status", "media_ids"], part["status"]?.stringValue != nil,
        let ids = Self.strings(part["media_ids"]), Set(ids).count == ids.count,
        ids.allSatisfy(Self.validID)
      else { return false }
    }
    if let reply = fields["in_reply_to_status_id"] {
      guard let id = reply.stringValue, Self.validID(id), quoteURL == nil,
        fields["auto_populate_reply_metadata"] == .bool(true), thread.isEmpty
      else { return false }
    } else if fields["auto_populate_reply_metadata"] != .bool(false) {
      return false
    }
    if let quote = fields["attachment_url"] {
      guard let text = quote.stringValue, let url = URL(string: text),
        ["x.com", "twitter.com"].contains(url.host()?.lowercased() ?? ""), url.scheme == "https",
        url.user() == nil, url.password() == nil, url.port == nil, url.query == nil,
        url.fragment == nil, url.path.split(separator: "/").count == 3,
        url.path.split(separator: "/").dropFirst().first == "status", thread.isEmpty
      else { return false }
    }
    if let value = fields["content_disclosure_options"] {
      guard let object = value.objectValue,
        Set(object.keys).isSubset(of: ["ai_generated_disclosure", "advertising_disclosure"])
      else { return false }
      if let ai = object["ai_generated_disclosure"] {
        guard
          ai
            == .object([
              "has_ai_generated_media": .bool(true),
              "ai_generated_detection_source": .string("UserDeclared"),
            ])
        else { return false }
      }
      if let paid = object["advertising_disclosure"],
        paid != .object(["is_paid_promotion": .bool(true)])
      {
        return false
      }
    }
    return true
  }
  public func matches(_ other: Self) -> Bool {
    // Every sent field has been observed to return. Presence, order and unknown values are
    // significant, including an absent reply versus a null one.
    isRestorable && other.isRestorable && fields == other.fields
  }
  public static func validID(_ text: String) -> Bool {
    !text.isEmpty && text.utf8.count <= 256
      && !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
  }
  private static func strings(_ value: JSONValue?) -> [String]? {
    guard let values = value?.arrayValue else { return nil }
    let strings = values.compactMap(\.stringValue)
    return strings.count == values.count ? strings : nil
  }
}

public enum ScheduledState: Sendable, Codable, Equatable {
  case scheduled
  case unknown(String?)
  public init(_ value: JSONValue?) {
    if value == .string("Scheduled") {
      self = .scheduled
    } else {
      self = .unknown(value?.stringValue)
    }
  }
}

public struct UnsentPost: Sendable, Equatable, Codable, Identifiable {
  public let id: String
  public let kind: UnsentKind
  public let content: UnsentContent
  public let executeAtSeconds: Int64?
  public let state: ScheduledState?
  public let authorID: String?
  public let savedAt: Date?
  public init(
    id: String, kind: UnsentKind, content: UnsentContent, executeAtSeconds: Int64? = nil,
    state: ScheduledState? = nil, authorID: String? = nil, savedAt: Date? = nil
  ) {
    self.id = id
    self.kind = kind
    self.content = content
    self.executeAtSeconds = executeAtSeconds
    self.state = state
    self.authorID = authorID
    self.savedAt = savedAt
  }
  public var executeAt: Date? { executeAtSeconds.map { Date(timeIntervalSince1970: Double($0)) } }
  public func matches(content: UnsentContent, scheduledAt: Date?) -> Bool {
    self.content == content && executeAt == scheduledAt
  }
  public func preservingKnownContent(from previous: Self?) -> Self {
    guard let previous, previous.id == id, previous.kind == kind else { return self }
    return Self(
      id: id, kind: kind, content: content.preservingKnownFields(from: previous.content),
      executeAtSeconds: executeAtSeconds, state: state, authorID: authorID,
      savedAt: savedAt ?? previous.savedAt)
  }
}
