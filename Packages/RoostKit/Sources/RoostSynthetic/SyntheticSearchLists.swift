#if DEBUG
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostLive
  import RoostPlatform
  import RoostProtocol

  actor SyntheticSearchLists: SearchSafetyChanging, SearchLanguageReading, ListMuting,
    ListBannerChanging
  {
    let service: AccountService
    let lists: (any ListManaging)?
    let mode: String
    var safety: [AccountRef: SearchSafety] = [:]
    var values: [AccountRef: [String: ListAppearance]] = [:]
    init(service: AccountService, lists: (any ListManaging)? = nil, mode: String = "success") {
      self.service = service
      self.lists = lists
      self.mode = mode
    }
    func languages(owner: AccountRef) async throws -> [SupportedLanguage] {
      try await service.validateImageAccess(owner)
      return [
        SupportedLanguage(code: "en", name: "English", localName: "English", status: "production"),
        SupportedLanguage(code: "zh-cn", name: "Chinese", localName: "简体中文", status: "production"),
      ]
    }
    func read(owner: AccountRef, fresh: Bool) async throws -> SearchSafetyRead {
      try await service.validateImageAccess(owner)
      return SearchSafetyRead(
        value: safety[owner] ?? SearchSafety(optInBlocking: true, optInFiltering: true),
        observation: try service.observations.begin(owner))
    }
    func change(_ setting: SearchSafetySetting, enabled: Bool, owner: AccountRef) async
      -> PostActionResult<SearchSafetyRead>
    {
      do {
        let old = try await read(owner: owner, fresh: true)
        safety[owner] = old.value.changing(setting, enabled: enabled)
        let next = SearchSafetyRead(
          value: safety[owner]!, observation: try service.observations.begin(owner))
        return .init(
          outcome: .confirmed(.ack), dispatched: true, value: next,
          observation: next.observation)
      } catch { return .init(outcome: .notSent(.superseded), dispatched: false) }
    }
    func read(_ listID: String, owner: AccountRef, fresh: Bool) async throws -> ListAppearanceRead {
      try await service.validateImageAccess(owner)
      let list =
        try await lists?.read(listID, owner: owner)
        ?? ListSummary(
          id: listID, name: "Reading list", isPrivate: true, memberCount: 0,
          following: true, ownerID: owner.id.userID)
      let old = values[owner]?[listID]
      let value = ListAppearance(
        list: list, muting: old?.muting ?? (mode == "mute-unknown" ? nil : mode == "mute-on"),
        banner: old?.banner
          ?? .defaultImage(URL(string: "https://pbs.twimg.com/media/SYNTHETIC-default.png")!))
      return ListAppearanceRead(value: value, observation: try service.observations.begin(owner))
    }
    func changeMuting(_ enabled: Bool, listID: String, owner: AccountRef) async -> PostActionResult<
      ListAppearanceRead
    > {
      do {
        let old = try await read(listID, owner: owner, fresh: true)
        if mode == "mute-write-unknown" { return .init(outcome: .unknown, dispatched: true) }
        values[owner, default: [:]][listID] = ListAppearance(
          list: old.value.list, muting: enabled, banner: old.value.banner)
        let next = try await read(listID, owner: owner, fresh: true)
        return .init(
          outcome: .confirmed(.readBack), dispatched: true, value: next,
          observation: next.observation)
      } catch { return .init(outcome: .notSent(.superseded), dispatched: false) }
    }
    func pending(listID: String, owner: AccountRef) async throws -> ListBannerReceipt? { nil }
    func changeBanner(_ file: URL?, listID: String, owner: AccountRef) async -> PostActionResult<
      ListAppearanceRead
    > {
      do {
        let old = try await read(listID, owner: owner, fresh: true)
        let url = URL(string: "https://pbs.twimg.com/media/SYNTHETIC-banner.png")!
        values[owner, default: [:]][listID] = ListAppearance(
          list: old.value.list, muting: old.value.muting,
          banner: file == nil ? .defaultImage(url) : .custom(mediaID: "SYNTHETIC-media", url: url))
        let next = try await read(listID, owner: owner, fresh: true)
        return .init(
          outcome: .confirmed(.readBack), dispatched: true, value: next,
          observation: next.observation)
      } catch { return .init(outcome: .notSent(.superseded), dispatched: false) }
    }
    func useCurrent(listID: String, owner: AccountRef) async throws -> ListAppearanceRead {
      try await read(listID, owner: owner, fresh: true)
    }
  }
#endif
