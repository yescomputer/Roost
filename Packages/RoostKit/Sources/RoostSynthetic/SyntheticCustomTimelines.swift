#if DEBUG
  import Foundation
  public import RoostAppleBridges
  public import RoostDomain
  public import RoostIdentity
  import RoostLive
  public import RoostPlatform
  import RoostProtocol
  import RoostText

  public nonisolated struct SyntheticCustomTimelines: CustomTimelinePreviewing {
    private let service: AccountService

    public init(service: AccountService) {
      self.service = service
    }

    public func preview(_ candidate: SniffedTimelineCandidate, owner: AccountRef) async throws
      -> SniffedTimelinePreview
    {
      let snapshot = await service.current
      guard snapshot?.isAccountVisible(owner.id) == true,
        snapshot?.accounts.contains(where: { $0.reference == owner && $0.status == .ready }) == true
      else {
        throw OwnershipError.superseded
      }
      if candidate.operationName == "UserPreferencesLookup" {
        throw NormalizationError.missingTimeline
      }
      let query = QueryIdentity(account: owner.id, timeline: .custom, owner: "synthetic-preview")
      guard
        let page = SyntheticTimelines.page(
          for: QueryIdentity(account: owner.id, timeline: .home),
          direction: .refresh)
      else {
        throw NormalizationError.missingTimeline
      }
      let profile = try NormalizationProfile(
        name: "synthetic." + candidate.operationName,
        version: 1,
        timelinePath: [],
        indexUnit: .unicodeScalar)
      let batch = try await TimelineResponseShape.discoveredURT.normalize(
        page.payload,
        profile: profile,
        context: NormalizationContext(
          query: query, direction: .refresh, responseRevision: "synthetic-preview"))
      return CustomTimelineProfileBuilder.summarize(batch)
    }

    public static func candidates(for preset: WebTimelineSnifferPreset)
      -> [SniffedTimelineCandidate]
    {
      let urls: [String]
      switch preset {
      case .explore:
        urls = [
          "https://x.com/i/api/graphql/OpSyntheticSearch01/SearchTimeline?variables=%7B%22rawQuery%22%3A%22swift%20concurrency%22%2C%22product%22%3A%22Latest%22%2C%22count%22%3A20%2C%22cursor%22%3A%22SYNTHETIC-PAGE-2%22%7D&features=%7B%22articles_preview_enabled%22%3Atrue%7D",
          "https://x.com/i/api/graphql/OpSyntheticLookup01/UserPreferencesLookup?variables=%7B%22section%22%3A%22explore%22%7D",
        ]
      case .lists:
        urls = [
          "https://x.com/i/api/graphql/OpSyntheticList01/ListLatestTweetsTimeline?variables=%7B%22listId%22%3A%229001%22%2C%22count%22%3A20%7D&features=%7B%22articles_preview_enabled%22%3Atrue%7D"
        ]
      case .communities:
        urls = [
          "https://x.com/i/api/graphql/OpSyntheticCommunity01/CommunityTweetsTimeline?variables=%7B%22communityId%22%3A%227001%22%2C%22rankingMode%22%3A%22Recency%22%7D"
        ]
      case .bookmarks:
        urls = [
          "https://x.com/i/api/graphql/OpSyntheticBookmark01/BookmarkSearchTimeline?variables=%7B%22rawQuery%22%3A%22architecture%22%2C%22count%22%3A20%7D"
        ]
      case .home:
        urls = [
          "https://x.com/i/api/graphql/OpSyntheticGeneric01/GenericTimelineById?variables=%7B%22timelineId%22%3A%22custom-curated%22%2C%22count%22%3A20%7D"
        ]
      }
      return urls.compactMap { raw in
        guard let url = URL(string: raw) else { return nil }
        return try? CustomTimelineSourceValidator.parseCandidate(method: "GET", url: url)
      }
    }
  }
#endif
