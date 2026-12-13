#if DEBUG
  import Foundation
  import RoostContracts
  public import RoostDomain
  public import RoostIdentity
  public import RoostNetworking
  public import RoostPlatform
  import RoostProtocol

  /// A value-free account of one live settings request, for Debug probe records: the outcome,
  /// status and service codes only, never the setting's value or the account's other settings.
  public struct SettingsRequestReport: ProbeReport, Codable, Equatable {
    public var name: String { "settings-" + action }
    public let contractID: String
    public let action: String
    public let outcome: String
    public let httpStatus: Int?
    public let serviceCodes: [Int]
  }

  /// A value-free account of one live community membership change, for Debug probe records.
  public struct CommunityMembershipReport: ProbeReport, Codable, Equatable {
    public var name: String { "community-" + (desired ? "join" : "leave") }
    public let contractID: String
    public let desired: Bool
    public let outcome: String
    public let httpStatus: Int?
    public let serviceCodes: [Int]
    public var action: String? = nil
  }

  /// A value-free account of one live follow change, for Debug probe records.
  public struct FollowReport: ProbeReport, Codable, Equatable {
    public var name: String { "follow-" + (desired ? "on" : "off") }
    public let contractID: String
    public let desired: Bool
    public let outcome: String
    public let httpStatus: Int?
    public let serviceCodes: [Int]
  }

  /// A value-free account of one live list follow change, for Debug probe records.
  public struct ListFollowReport: ProbeReport, Codable, Equatable {
    public var name: String { "list-follow-" + (desired ? "on" : "off") }
    public let contractID: String
    public let desired: Bool
    public let outcome: String
    public let httpStatus: Int?
    public let serviceCodes: [Int]
  }

  public struct ListManagementReport: ProbeReport, Codable {
    public var name: String { "list-management-" + operation }
    public let contractID: String
    public let operation: String
    public let outcome: String
    public let httpStatus: Int?
    public let serviceCodes: [Int]
  }

  /// A value-free account of one live timeline read, for Debug probe records: counts, categories
  /// and codes only, never content, identities, cursors or credentials.
  public struct TimelineReadReport: ProbeReport, Codable, Equatable {
    public var name: String { "read-" + timeline.rawValue }
    public let contractID: String
    public let profileVersion: Int?
    public let excludedTopicCount: Int?
    public let timeline: TimelineKind
    public let direction: String
    public let outcome: String
    public let httpStatus: Int?
    public let serviceCodes: [Int]
    public let entries: Int
    public let posts: Int
    public let users: Int
    public let cursors: [String]
    public let issues: [String: Int]
    public init(
      contractID: String, profileVersion: Int?, excludedTopicCount: Int?, timeline: TimelineKind,
      direction: String, outcome: String, httpStatus: Int?, serviceCodes: [Int], entries: Int,
      posts: Int, users: Int, cursors: [String], issues: [String: Int]
    ) {
      self.contractID = contractID
      self.profileVersion = profileVersion
      self.excludedTopicCount = excludedTopicCount
      self.timeline = timeline
      self.direction = direction
      self.outcome = outcome
      self.httpStatus = httpStatus
      self.serviceCodes = serviceCodes
      self.entries = entries
      self.posts = posts
      self.users = users
      self.cursors = cursors
      self.issues = issues
    }
  }

  /// A value-free account of one live upload step, for Debug probe records.
  public struct MediaUploadReport: ProbeReport, Codable, Equatable {
    public var name: String { "upload-" + command.lowercased() }
    public let contractID: String
    public let command: String
    public let outcome: String
    public let httpStatus: Int?
    public let serviceCodes: [Int]
  }

  public struct ProfileEditingReport: ProbeReport, Codable, Equatable {
    public var name: String { "profile-edit-" + action }
    public let contractID: String
    public let action: String
    public let outcome: String
    public let httpStatus: Int?
    public let serviceCodes: [Int]
    public init(
      contractID: String, action: String, outcome: String, httpStatus: Int?, serviceCodes: [Int]
    ) {
      self.contractID = contractID
      self.action = action
      self.outcome = outcome
      self.httpStatus = httpStatus
      self.serviceCodes = serviceCodes
    }
  }

  /// A value-free account of one live pinning change, for Debug probe records.
  public struct PinningReport: ProbeReport, Codable, Equatable {
    public var name: String { "pin-" + kind }
    public let contractID: String
    public let kind: String
    public let items: Int
    public let outcome: String
    public let httpStatus: Int?
    public let serviceCodes: [Int]
  }

  /// A value-free account of one live post write, for Debug probe records: action, direction,
  /// outcome, status and service codes, never the post or the account.
  public struct PostMutationReport: ProbeReport, Codable, Equatable {
    public var name: String { "write-" + action + (desired ? "-on" : "-off") }
    public let contractID: String
    public let action: String
    public let desired: Bool
    public let outcome: String
    public let httpStatus: Int?
    public let serviceCodes: [Int]
  }

  /// A value-free account of one live translation, for Debug probe records: outcome, status,
  /// service codes and the translated text's length only, never the text or the post.
  public struct TranslationRequestReport: ProbeReport, Codable, Equatable {
    public var name: String { "translation" }
    public let contractID: String
    public let outcome: String
    public let httpStatus: Int?
    public let serviceCodes: [Int]
    public let characters: Int
  }

  public struct PostManagementReport: ProbeReport, Codable {
    public var name: String { "post-management-" + action }
    public let contractID: String
    public let action: String
    public let outcome: String
    public let httpStatus: Int?
    public let serviceCodes: [Int]
  }

  /// A value-free account of one live post creation or deletion, for Debug probe records.
  public struct PublishingReport: ProbeReport, Codable, Equatable {
    public var name: String { "publish-" + kind }
    public let contractID: String
    public let kind: String
    public let outcome: String
    public let httpStatus: Int?
    public let serviceCodes: [Int]
    public init(
      contractID: String, kind: String, outcome: String, httpStatus: Int?, serviceCodes: [Int]
    ) {
      self.contractID = contractID
      self.kind = kind
      self.outcome = outcome
      self.httpStatus = httpStatus
      self.serviceCodes = serviceCodes
    }
  }

  public struct SnoozeReadReport: ProbeReport, Codable, Equatable {
    public var name: String { "snooze-catalog" }
    public let contractID: String
    public let outcome: String
    public let httpStatus: Int?
    public let serviceCodes: [Int]
    public let topicCount: Int?
  }

  /// A value-free account of one completion read, for Debug probe records.
  public struct TypeaheadReport: ProbeReport, Codable, Equatable {
    public var name: String { "typeahead-" + context.rawValue }
    public let contractID: String
    public let context: TypeaheadContext
    public let outcome: String
    public let httpStatus: Int?
    public let serviceCodes: [Int]
    public let users: Int?
    public let topics: Int?
  }

  public struct GifReadReport: ProbeReport, Codable, Equatable {
    public var name: String { "gif-" + kind }
    public let contractID: String
    public let kind: String
    public let outcome: String
    public let httpStatus: Int?
    public let serviceCodes: [Int]
    public let items: Int?
    public let hasNextCursor: Bool?
  }

  /// Values and account identities never enter this diagnostic record.
  public struct UserActionReport: ProbeReport, Codable, Equatable {
    public var name: String { "user-action-" + action }
    public let contractID: String
    public let action: String
    public let outcome: String
    public let httpStatus: Int?
    public let serviceCodes: [Int]
  }

  /// A value-free account of one material read, for Debug probe records.
  public struct WebClientMaterialReport: ProbeReport, Codable, Equatable {
    public var name: String { "material" }
    public enum Outcome: String, Sendable, Codable {
      case ready, unavailable, missingScript, ambiguousScript, missingBearer, ambiguousBearer
      case accountMismatch, sessionExpired, scriptFailed, requestFailed, challenged
    }
    public let outcome: Outcome
    public let scriptFound: Bool
    public let bearerLength: Int?
    public let sessionFound: Bool
    /// Whether the page's session user equals the account's twid identity; nil when unknown.
    public let sessionMatchesAccount: Bool?
  }

  /// Counts and fixed categories from the home response; never its URL, HTML or header values.
  public struct WebClientDocumentReport: ProbeReport, Codable, Equatable {
    public var name: String { "web-document" }
    public enum Route: String, Sendable, Codable {
      case root, home, login, accountAccess, other
    }
    public let httpStatus: Int
    public let route: Route
    public let responseBytes: Int
    public let htmlContentType: Bool
    public let initialStateMarker: Bool
    public let scriptTags: Int
    public let responsiveWebReferences: Int
    public let mainBundleReferences: Int
    public let recognizedMainScripts: Int
    public let metaRefresh: Bool
    public let locationNavigation: Bool
    public let challengeMarkup: Bool
  }

  extension WebClientDocument {
    public static func report(_ response: NetworkResponse) -> WebClientDocumentReport {
      let page = String(decoding: response.body, as: UTF8.self)
      let route: WebClientDocumentReport.Route
      switch response.url.path {
      case "", "/": route = .root
      case "/home": route = .home
      case "/login", "/i/flow/login": route = .login
      case "/account/access": route = .accountAccess
      default: route = .other
      }
      return WebClientDocumentReport(
        httpStatus: response.status, route: route, responseBytes: response.body.count,
        htmlContentType: response.headers["content-type"]?.lowercased().contains("text/html")
          == true,
        initialStateMarker: page.contains("window.__INITIAL_STATE__"),
        scriptTags: matches(#"(?i)<script\b"#, in: page, group: 0).count,
        responsiveWebReferences: matches(#"responsive-web"#, in: page, group: 0).count,
        mainBundleReferences: matches(#"main\.[A-Za-z0-9_-]+\.js"#, in: page, group: 0).count,
        recognizedMainScripts: Set(matches(scriptPattern, in: page, group: 0)).count,
        metaRefresh: page.range(
          of: #"(?i)<meta\b[^>]*http-equiv\s*=\s*["']?refresh\b"#,
          options: .regularExpression) != nil,
        locationNavigation: page.range(
          of: #"(?:window\.)?location(?:\.href|\.replace|\.assign)?\s*(?:=|\()"#,
          options: .regularExpression) != nil,
        challengeMarkup: page.contains("/cdn-cgi/challenge-platform/") || page.contains("cf-chl-")
      )
    }
  }

  extension LiveRequestSender {
    func observeResponse(_ contractID: String, _ data: @autoclosure () -> JSONValue) {
      responses?(contractID, data())
    }

    func recordSettings(
      contractID: String, action: String, failure: (any Error)?, status: Int?,
      successOutcome: String = "committed"
    ) {
      let (outcome, httpStatus, codes) =
        failure.map(RequestOutcome.describe) ?? (successOutcome, status, [])
      report?(
        SettingsRequestReport(
          contractID: contractID, action: action, outcome: outcome, httpStatus: httpStatus,
          serviceCodes: codes))
    }

    func recordSettingsOutcome(
      contractID: String, action: String, outcome: String, httpStatus: Int?, serviceCodes: [Int]
    ) {
      report?(
        SettingsRequestReport(
          contractID: contractID, action: action, outcome: outcome, httpStatus: httpStatus,
          serviceCodes: serviceCodes))
    }

    func recordExploreFailure(action: String, error: any Error) {
      let (transportOutcome, status, codes) = RequestOutcome.describe(error)
      let outcome: String
      if let failure = error as? ExploreError {
        switch failure {
        case .malformed: outcome = "malformed"
        case .incomplete: outcome = "incomplete"
        case .conflict: outcome = "conflict"
        case .unavailable: outcome = "unavailable"
        case .staleTarget: outcome = "stale-target"
        case .pending: outcome = "pending"
        }
      } else {
        outcome = transportOutcome
      }
      report?(
        SettingsRequestReport(
          contractID: "X-REST-31", action: action, outcome: outcome, httpStatus: status,
          serviceCodes: codes))
    }

    func recordCommunityMembership(
      contractID: String, desired: Bool, requestingApproval: Bool, failure: (any Error)?,
      status: Int?
    ) {
      guard let report else { return }
      let (outcome, httpStatus, codes) =
        failure.map(RequestOutcome.describe) ?? ("committed", status, [])
      report(
        CommunityMembershipReport(
          contractID: contractID, desired: desired, outcome: outcome, httpStatus: httpStatus,
          serviceCodes: codes, action: requestingApproval ? "requestToJoin" : nil))
    }

    func recordFollow(contractID: String, desired: Bool, failure: (any Error)?, status: Int?) {
      guard let report else { return }
      let (outcome, httpStatus, codes) =
        failure.map(RequestOutcome.describe) ?? ("committed", status, [])
      report(
        FollowReport(
          contractID: contractID, desired: desired, outcome: outcome, httpStatus: httpStatus,
          serviceCodes: codes))
    }

    func recordListFollow(contractID: String, desired: Bool, failure: (any Error)?, status: Int?) {
      guard let report else { return }
      let (outcome, httpStatus, codes) =
        failure.map(RequestOutcome.describe) ?? ("committed", status, [])
      report(
        ListFollowReport(
          contractID: contractID, desired: desired, outcome: outcome, httpStatus: httpStatus,
          serviceCodes: codes))
    }

    func recordListManagement(
      contractID: String, operation: String, failure: (any Error)?, status: Int?
    ) {
      let (outcome, httpStatus, codes) =
        failure.map(RequestOutcome.describe) ?? ("acknowledged", status, [])
      report?(
        ListManagementReport(
          contractID: contractID, operation: operation, outcome: outcome, httpStatus: httpStatus,
          serviceCodes: codes))
    }

    func recordMediaUpload(contractID: String, command: String, failure: (any Error)?, status: Int?)
    {
      guard let report else { return }
      let (outcome, httpStatus, codes) =
        failure.map(RequestOutcome.describe) ?? ("committed", status, [])
      report(
        MediaUploadReport(
          contractID: contractID, command: command, outcome: outcome, httpStatus: httpStatus,
          serviceCodes: codes))
    }

    func recordProfileEdit(contractID: String, action: String, failure: (any Error)?, status: Int?)
    {
      let (outcome, httpStatus, codes) =
        failure.map(RequestOutcome.describe) ?? ("committed", status, [])
      report?(
        ProfileEditingReport(
          contractID: contractID, action: action, outcome: outcome, httpStatus: httpStatus,
          serviceCodes: codes))
    }

    func recordPinning(
      contractID: String, kind: String, items: Int, failure: (any Error)?, status: Int?
    ) {
      guard let report else { return }
      let (outcome, httpStatus, codes) =
        failure.map(RequestOutcome.describe) ?? ("committed", status, [])
      report(
        PinningReport(
          contractID: contractID, kind: kind, items: items, outcome: outcome,
          httpStatus: httpStatus, serviceCodes: codes))
    }

    func recordPostMutation(
      contractID: String, action: String, desired: Bool, outcome: String, status: Int?,
      codes: [Int]
    ) {
      report?(
        PostMutationReport(
          contractID: contractID, action: action, desired: desired, outcome: outcome,
          httpStatus: status, serviceCodes: codes))
    }

    func recordPostManagement(
      contractID: String, action: String, failure: (any Error)?, status: Int?
    ) {
      let (outcome, httpStatus, codes) =
        failure.map(RequestOutcome.describe) ?? ("acknowledged", status, [])
      report?(
        PostManagementReport(
          contractID: contractID, action: action, outcome: outcome, httpStatus: httpStatus,
          serviceCodes: codes))
    }

    func recordPublishing(contractID: String, kind: String, failure: (any Error)?, status: Int?) {
      guard let report else { return }
      let (outcome, httpStatus, codes) =
        failure.map(RequestOutcome.describe) ?? ("committed", status, [])
      report(
        PublishingReport(
          contractID: contractID, kind: kind, outcome: outcome, httpStatus: httpStatus,
          serviceCodes: codes))
    }

    func recordTranslation(
      contractID: String, failure: (any Error)?, status: Int?, characters: Int
    ) {
      guard let report else { return }
      let (outcome, httpStatus, codes) =
        failure.map(RequestOutcome.describe) ?? ("committed", status, [])
      report(
        TranslationRequestReport(
          contractID: contractID, outcome: outcome, httpStatus: httpStatus, serviceCodes: codes,
          characters: failure == nil ? characters : 0))
    }

    func recordSnoozeRead(contractID: String, failure: (any Error)?, status: Int?, count: Int?) {
      let (outcome, httpStatus, codes) =
        failure.map(RequestOutcome.describe) ?? ("committed", status, [])
      report?(
        SnoozeReadReport(
          contractID: contractID, outcome: outcome, httpStatus: httpStatus, serviceCodes: codes,
          topicCount: failure == nil ? count : nil))
    }

    func recordTypeahead(
      contractID: String, context: TypeaheadContext, failure: (any Error)?, status: Int?
    ) {
      let (outcome, httpStatus, codes) =
        failure.map(RequestOutcome.describe) ?? ("committed", status, [])
      report?(
        TypeaheadReport(
          contractID: contractID, context: context, outcome: outcome, httpStatus: httpStatus,
          serviceCodes: codes, users: nil, topics: nil))
    }

    func recordGifRead(
      contractID: String, kind: String, failure: (any Error)?, status: Int?, page: GifPage?
    ) {
      let (outcome, httpStatus, codes) =
        failure.map(RequestOutcome.describe) ?? ("committed", status, [])
      report?(
        GifReadReport(
          contractID: contractID, kind: kind, outcome: outcome, httpStatus: httpStatus,
          serviceCodes: codes, items: page?.items.count,
          hasNextCursor: page.map { $0.nextCursor != nil }))
    }

    func recordUserAction(contractID: String, action: String, failure: (any Error)?, status: Int?) {
      guard let report else { return }
      let (outcome, httpStatus, codes) =
        failure.map(RequestOutcome.describe) ?? ("acknowledged", status, [])
      report(
        UserActionReport(
          contractID: contractID, action: action, outcome: outcome, httpStatus: httpStatus,
          serviceCodes: codes))
    }

    func recordTimelineUnconfigured(
      _ ticket: TimelineLoadTicket, contractID: String?, reason: String
    ) {
      report?(
        TimelineReadReport(
          contractID: contractID ?? "", profileVersion: nil,
          excludedTopicCount: ticket.binding.query.excludedTopicIDs.count,
          timeline: ticket.binding.query.timeline,
          direction: "\(ticket.direction)", outcome: reason, httpStatus: nil, serviceCodes: [],
          entries: 0, posts: 0, users: 0, cursors: [], issues: [:]))
    }

    func recordTimelineRead(
      _ ticket: TimelineLoadTicket, profile: TimelineRequestProfile, batch: NormalizedBatch?,
      failure: (any Error)?, staged: Bool, httpStatus: Int?
    ) {
      guard let report else { return }
      let (outcome, status, codes) =
        failure.map(RequestOutcome.describe) ?? (staged ? "staged" : "committed", httpStatus, [])
      var issues: [String: Int] = [:]
      for issue in batch?.issues ?? [] { issues[issue.reason.rawValue, default: 0] += 1 }
      var entries = 0
      for instruction in batch?.patch.instructions ?? [] {
        if case .add(let added) = instruction { entries += added.count }
      }
      report(
        TimelineReadReport(
          contractID: profile.endpoint.key.contractID,
          profileVersion: profile.endpoint.key.profileVersion,
          excludedTopicCount: ticket.binding.query.excludedTopicIDs.count,
          timeline: ticket.binding.query.timeline,
          direction: "\(ticket.direction)", outcome: outcome, httpStatus: status,
          serviceCodes: codes, entries: entries, posts: batch?.entities.posts.count ?? 0,
          users: batch?.entities.users.count ?? 0,
          cursors: (batch?.patch.cursors.keys.map(LiveTimelineDataSource.category) ?? []).sorted(),
          issues: issues))
    }
  }
#else
  import RoostDomain
  import RoostIdentity

  extension LiveRequestSender {
    func observeResponse(_ contractID: String, _ data: @autoclosure () -> JSONValue) {}
    func recordSettings(
      contractID: String, action: String, failure: (any Error)?, status: Int?,
      successOutcome: String = "committed"
    ) {}
    func recordSettingsOutcome(
      contractID: String, action: String, outcome: String, httpStatus: Int?, serviceCodes: [Int]
    ) {}
    func recordExploreFailure(action: String, error: any Error) {}
    func recordCommunityMembership(
      contractID: String, desired: Bool, requestingApproval: Bool, failure: (any Error)?,
      status: Int?
    ) {}
    func recordFollow(contractID: String, desired: Bool, failure: (any Error)?, status: Int?) {}
    func recordListFollow(contractID: String, desired: Bool, failure: (any Error)?, status: Int?) {}
    func recordListManagement(
      contractID: String, operation: String, failure: (any Error)?, status: Int?
    ) {}
    func recordMediaUpload(contractID: String, command: String, failure: (any Error)?, status: Int?)
    {}
    func recordProfileEdit(contractID: String, action: String, failure: (any Error)?, status: Int?)
    {}
    func recordPinning(
      contractID: String, kind: String, items: Int, failure: (any Error)?, status: Int?
    ) {}
    func recordPostMutation(
      contractID: String, action: String, desired: Bool, outcome: String, status: Int?,
      codes: [Int]
    ) {}
    func recordPostManagement(
      contractID: String, action: String, failure: (any Error)?, status: Int?
    ) {}
    func recordPublishing(contractID: String, kind: String, failure: (any Error)?, status: Int?) {}
    func recordTranslation(
      contractID: String, failure: (any Error)?, status: Int?, characters: Int
    ) {}
    func recordSnoozeRead(contractID: String, failure: (any Error)?, status: Int?, count: Int?) {}
    func recordTypeahead(
      contractID: String, context: TypeaheadContext, failure: (any Error)?, status: Int?
    ) {}
    func recordGifRead(
      contractID: String, kind: String, failure: (any Error)?, status: Int?, page: GifPage?
    ) {}
    func recordUserAction(contractID: String, action: String, failure: (any Error)?, status: Int?) {
    }
    func recordTimelineUnconfigured(
      _ ticket: TimelineLoadTicket, contractID: String?, reason: String
    ) {}
    func recordTimelineRead(
      _ ticket: TimelineLoadTicket, profile: TimelineRequestProfile, batch: NormalizedBatch?,
      failure: (any Error)?, staged: Bool, httpStatus: Int?
    ) {}
  }
#endif
