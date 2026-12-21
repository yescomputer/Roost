import Foundation
import RoostContracts
import RoostIdentity
import Testing

struct ContractTests {
  /// Reviewed records bind a snapshot contract to an observation. Only records `enabled.json`
  /// enables with fixtures reach the app, and each runs only with its exact key.
  @Test func pollCardCreationKeepsItsExactHTTPKeyAfterEnablement() throws {
    let registry = EndpointRegistry.bundled
    let record = try #require(registry.reviewed(.rweb019Web1))
    #expect(record.operationID == nil)
    #expect(record.method == "POST" && record.encoding == .form && record.response == .json)
    #expect(record.url == "https://caps.x.com/v2/cards/create.json")
    #expect(record.key.path == "/v2/cards/create.json")
    #expect(record.requestVariables == ["card_data"] && record.features == nil)
    #expect(try registry.require(record.key).id == record.id)
    #expect(throws: ReviewedEndpointError.undeclaredVariable) {
      try record.variables(adding: ["tweet_text": .string("Synthetic caption")])
    }
  }

  @Test func threeChoiceCardProfileKeepsItsOwnEnabledKey() throws {
    let registry = EndpointRegistry.bundled
    let two = try #require(registry.reviewed(.rweb019Web1))
    let three = try #require(registry.reviewed(.rweb019Web2))
    #expect(two.key != three.key && two.digest != three.digest)
    #expect(two.url == three.url && three.profileVersion == 2)
    #expect(try registry.require(three.key).id == three.id)
  }

  @Test func fourChoiceCardProfileKeepsItsOwnEnabledKey() throws {
    let registry = EndpointRegistry.bundled
    let four = try #require(registry.reviewed(.rweb019Web3))
    #expect(four.profileVersion == 3)
    #expect(try registry.require(four.key).id == four.id)
    for id: EndpointID in [.rweb019Web1, .rweb019Web2] {
      let earlier = try #require(registry.reviewed(id))
      #expect(earlier.key != four.key && earlier.digest != four.digest)
    }
  }

  @Test func variablePollDurationUsesItsOwnEnabledKey() throws {
    let registry = EndpointRegistry.bundled
    let variable = try #require(registry.reviewed(.rweb019Web4))
    #expect(variable.profileVersion == 4)
    #expect(try registry.require(variable.key).id == variable.id)
    for id: EndpointID in [.rweb019Web1, .rweb019Web2, .rweb019Web3] {
      let old = try #require(registry.reviewed(id))
      #expect(old.key != variable.key && old.digest != variable.digest)
    }
  }

  /// Following in X's popular order is the same request with ranking turned on, under its own key.
  @Test func popularFollowingDiffersFromLatestOnlyInRanking() throws {
    let registry = EndpointRegistry.bundled
    let latest = try #require(registry.reviewed(.rweb001Web1))
    let popular = try #require(registry.reviewed(.rweb001Web2))
    #expect(latest.operationName == "HomeLatestTimeline")
    #expect(popular.operationName == latest.operationName)
    #expect(popular.operationID == latest.operationID)
    #expect(popular.key != latest.key && popular.digest != latest.digest)
    let latestVariables = try latest.variables()
    var popularVariables = try popular.variables()
    #expect(latestVariables["enableRanking"] == .bool(false))
    #expect(popularVariables["enableRanking"] == .bool(true))
    popularVariables["enableRanking"] = .bool(false)
    #expect(popularVariables == latestVariables)
    #expect(popular.features == latest.features && popular.requestVariables == ["cursor"])
  }

  @Test func reviewedRecordsRunOnlyWithTheirExactKeyAndEnablement() throws {
    let registry = EndpointRegistry.bundled
    let home = try #require(registry.reviewed(.xgql351Web1))
    #expect(home.contractID == "XGQL-351")
    #expect(home.operationName == "HomeTimeline")
    #expect(home.key.path == "/i/api/graphql/\(home.operationID ?? "")/HomeTimeline")
    #expect(home.bearer == .webClient)
    #expect(home.digest.count == 64)
    for record in registry.reviewed {
      #expect(try registry.require(record.key) == record)
    }
    // Enabled on 2026-09-26 with fixtures and the channel probe record, and X's translation, the
    // writes and the pinned set on 2026-09-28; the topic directory, topic pinning and Home with
    // topic exclusions on 2026-10-05; NS and RP additions through 2026-10-08.
    #expect(
      Set(registry.reviewed.map(\.id)) == [
        "X-REST-30.web.1", "X-REST-31.web.1", "RWEB-093.web.1", "RWEB-094.web.1",
        "RWEB-095.web.1", "RWEB-097.web.1", "RWEB-098.web.1", "RWEB-098.web.2",
        "RWEB-096.web.1", "RWEB-096.web.2", "RWEB-096.web.3", "RWEB-096.web.4",
        "RWEB-096.web.5", "RWEB-096.web.6",
        "RWEB-086.web.1", "RWEB-087.web.1", "RWEB-088.web.1", "RWEB-089.web.2",
        "RWEB-090.web.1", "RWEB-091.web.1", "RWEB-092.web.1", "X-REST-23.web.1", "X-REST-23.web.2",
        "X-REST-01.web.4",
        "X-REST-01.web.2", "RWEB-069.web.1",
        "X-REST-01.web.3", "RWEB-070.web.1", "RWEB-071.web.1", "RWEB-072.web.1", "RWEB-073.web.1",
        "XGQL-398.web.3", "RWEB-079.web.1", "RWEB-008.web.3", "RWEB-008.web.2", "XGQL-250.web.1",
        "RWEB-080.web.1", "RWEB-081.web.1", "RWEB-082.web.1", "RWEB-083.web.1", "RWEB-084.web.1",
        "RWEB-085.web.1", "RWEB-078.web.1", "RWEB-074.web.1", "RWEB-075.web.1", "RWEB-076.web.1",
        "RWEB-077.web.1",
        "X-REST-12.web.1", "X-REST-13.web.1", "XGQL-437.web.1",
        "X-WEB-03.web.1", "XGQL-351.web.1", "XGQL-440.web.1", "RWEB-001.web.1", "RWEB-001.web.2",
        "RWEB-002.web.1",
        "RWEB-003.web.1", "RWEB-004.web.1", "X-REST-01.web.1", "XGQL-398.web.1",
        "XGQL-438.web.1", "XGQL-439.web.1", "RWEB-006.web.1", "RWEB-007.web.1", "RWEB-008.web.1",
        "X-REST-32.web.1", "RWEB-099.web.1", "RWEB-100.web.1",
        "XGQL-339.web.1", "XGQL-150.web.1", "XGQL-316.web.1",
        "XGQL-323.web.1", "RWEB-009.web.1", "RWEB-010.web.1", "XGQL-317.web.1", "XGQL-324.web.1",
        "X-REST-09.web.1", "X-REST-10.web.1", "RWEB-005.web.1", "XGQL-378.web.1",
        "XGQL-154.web.1", "RWEB-011.web.1", "RWEB-012.web.1", "RWEB-013.web.1",
        "RWEB-014.web.1", "RWEB-015.web.1", "RWEB-016.web.1", "RWEB-017.web.1", "X-MEDIA-01.web.1",
        "X-MEDIA-02.web.1", "X-MEDIA-01.web.2", "X-MEDIA-01.web.3", "X-MEDIA-01.web.4",
        "X-MEDIA-01.web.5", "RWEB-018.web.1", "XGQL-351.web.2", "RWEB-019.web.1", "XGQL-317.web.2",
        "RWEB-019.web.2", "RWEB-019.web.3", "RWEB-019.web.4", "X-CARD-01.web.1", "X-CARD-01.web.2",
        "X-REST-05.web.1", "X-REST-06.web.1", "X-REST-07.web.1", "X-REST-08.web.1",
        "X-MEDIA-01.web.6", "RWEB-020.web.1", "X-MEDIA-01.web.7",
        "RWEB-019.web.5", "XGQL-317.web.3", "RWEB-021.web.1", "XGQL-154.web.2", "XGQL-351.web.3",
        "RWEB-022.web.1", "RWEB-023.web.1", "RWEB-024.web.1", "RWEB-025.web.1", "RWEB-026.web.1",
        "RWEB-027.web.1",
        "RWEB-028.web.1",
        "RWEB-029.web.1",
        "RWEB-030.web.1",
        "RWEB-031.web.1",
        "RWEB-032.web.1",
        "XGQL-317.web.4",
        "XGQL-317.web.5",
        "XGQL-317.web.6",
        "XGQL-317.web.7",
        "XGQL-317.web.8",
        "XGQL-317.web.9",
        "XGQL-317.web.10",
        "RWEB-033.web.1",
        "RWEB-034.web.1",
        "RWEB-035.web.1",
        "RWEB-036.web.1",
        "RWEB-037.web.1",
        "XGQL-373.web.1",
        "XGQL-379.web.1",
        "XGQL-153.web.1",
        "RWEB-038.web.1",
        "RWEB-039.web.1",
        "RWEB-040.web.1",
        "RWEB-041.web.1",
        "XGQL-440.web.2",
        "X-REST-02.web.1", "XGQL-439.web.2", "X-MEDIA-01.web.8",
        "X-REST-03.web.1", "X-MEDIA-01.web.9", "X-REST-04.web.1",
        "RWEB-042.web.1", "RWEB-043.web.1",
        "XGQL-398.web.2", "RWEB-044.web.1", "RWEB-045.web.1",
        // List and community directories, 2026-10-19.
        "RWEB-046.web.1", "RWEB-047.web.1", "RWEB-048.web.1", "RWEB-049.web.1", "RWEB-050.web.1",
        "RWEB-051.web.1", "RWEB-052.web.1", "RWEB-053.web.1", "RWEB-054.web.1", "RWEB-055.web.1",
        "RWEB-056.web.1", "RWEB-057.web.1", "RWEB-058.web.1", "RWEB-059.web.1", "RWEB-060.web.1",
        // CE-13a, 2026-10-19: five reply audiences, content disclosures and media warnings.
        "XGQL-317.web.12", "RWEB-034.web.2", "XGQL-118.web.1", "XGQL-119.web.1",
        "X-MEDIA-02.web.2",
        // CE-13b, 2026-10-20: typeahead, photo tags, X's own GIF search and Post Video.
        "X-REST-24.web.1", "RWEB-061.web.1", "RWEB-062.web.1", "X-MEDIA-01.web.11",
        "X-MEDIA-01.web.10",
        "RWEB-063.web.1", "XGQL-422.web.1", "XGQL-334.web.1", "RWEB-064.web.1", "XGQL-322.web.1",
        "RWEB-065.web.1", "RWEB-066.web.1", "RWEB-067.web.1", "RWEB-068.web.1",
        "X-MEDIA-02.web.3", "XGQL-317.web.13",
      ])
    // The joined communities read was observed without features, and sends none.
    let joined = try #require(registry.reviewed(.rweb011Web1))
    #expect(joined.features == nil)
    #expect(try joined.variables().isEmpty)
    // Following is a form POST under x.com/i/api: fixed fields plus the user's ID only.
    for id: EndpointID in [.xRest09Web1, .xRest10Web1] {
      let follow = try #require(registry.reviewed(id))
      #expect(follow.encoding == .form && follow.baseURL?.host() == "x.com")
      #expect(follow.requestVariables == ["user_id"] && follow.requiredRoots == ["id_str"])
      #expect(try follow.variables().count == 12)
    }
    // CreateTweet's observed body nests fixed values (annotation options) and carries
    // features; the text, a reply, a quote address and the media are the caller's.
    let create = try #require(registry.reviewed(.xgql317Web1))
    #expect(Set(create.requestVariables) == ["tweet_text", "reply", "attachment_url", "media"])
    #expect(create.features?.isEmpty == false)
    #expect(try create.variables()["media"] == nil)
    // Photo uploads: only the observed steps and kinds, on upload.x.com, with no transaction ID.
    let upload = try #require(registry.reviewed(.xMedia01Web1))
    #expect(upload.encoding == .mediaUpload && upload.transactionID == .omitted)
    #expect(upload.requestValues["command"] == ["INIT", "APPEND", "FINALIZE"])
    #expect(upload.requestValues["media_category"] == ["tweet_image"])
    #expect(throws: (any Error).self) {
      try upload.variables(adding: ["command": .string("STATUS")])
    }
    let gif = try #require(registry.reviewed(.xMedia01Web2))
    #expect(gif.requestValues["media_type"] == ["image/gif"])
    #expect(gif.requestValues["media_category"] == ["tweet_gif"])
    #expect(!gif.requestVariables.contains("original_md5"))
    let status = try #require(registry.reviewed(.xMedia01Web3))
    #expect(status.method == "GET" && status.requestValues["command"] == ["STATUS"])
    let video = try #require(registry.reviewed(.xMedia01Web4))
    #expect(video.requestValues["media_category"] == ["amplify_video"])
    #expect(video.requestValues["command"] == ["INIT", "APPENDMULTI", "FINALIZE"])
    #expect(video.requestValues["allow_async"] == ["true"])
    // The post writes carry only queryId and the post's ID: no features, toggles or fixed
    // variables.
    for id: EndpointID in [
      .xgql339Web1, .xgql150Web1, .xgql316Web1, .xgql323Web1, .rweb009Web1, .rweb010Web1,
    ] {
      let write = try #require(registry.reviewed(id))
      #expect(write.method == "POST" && write.encoding == .postObject)
      #expect(write.features == nil && write.fieldToggles == nil && write.bodyFields == ["queryId"])
      #expect(try write.variables().isEmpty && write.requestVariables.count == 1)
    }
    let translation = try #require(registry.reviewed(.xRest32Web1))
    #expect(translation.encoding == .postText && translation.response == .jsonLines)
    #expect(translation.transactionID == .required && translation.bearer == .webClient)
    #expect(
      try translation.variables(adding: ["id": .string("1"), "dst_lang": .string("zh")])
        == ["content_type": .string("POST"), "id": .string("1"), "dst_lang": .string("zh")])
    #expect(throws: ReviewedEndpointError.undeclaredVariable) {
      try translation.variables(adding: ["text": .string("SYNTHETIC")])
    }
    // The pinned set, seen non-empty on 2026-09-28, and pinning communities.
    _ = try #require(registry.reviewed(.rweb005Web1))
    let pin = try #require(registry.reviewed(.xgql378Web1))
    #expect(pin.requestVariables == ["pinnedTimelineItem"] && pin.features?.isEmpty == false)
    // Any change to the key (operation ID, encoding, profile version) finds no record.
    let drifted = EndpointKey(
      contractID: home.contractID, channel: .web, operationID: "ob5uGlwVI-iAKKFx9YXoqg",
      path: home.key.path, encoding: home.encoding, profileVersion: home.profileVersion)
    #expect(throws: ContractError.unavailable) { try registry.require(drifted) }
    let reencoded = EndpointKey(
      contractID: home.contractID, channel: .web, operationID: home.operationID,
      path: home.key.path, encoding: .postObject, profileVersion: home.profileVersion)
    #expect(throws: ContractError.unavailable) { try registry.require(reencoded) }
  }

  @Test func ownProfileUploadsAndTextUseSeparateReviewedKeys() throws {
    let registry = EndpointRegistry.bundled
    for id: EndpointID in [
      .xRest02Web1, .xgql439Web2, .xMedia01Web8,
      .xRest03Web1, .xMedia01Web9, .xRest04Web1,
    ] {
      let record = try #require(registry.reviewed(id))
      #expect(try registry.require(record.key) == record)
    }
    let text = try #require(registry.reviewed(.xRest02Web1))
    #expect(
      !text.requestVariables.contains("screen_name") && !text.requestVariables.contains("media_id"))
    #expect(text.requestVariables.contains("birthdate_day") && text.transactionID == .required)
    let avatar = try #require(registry.reviewed(.xMedia01Web8))
    let banner = try #require(registry.reviewed(.xMedia01Web9))
    #expect(!avatar.requestVariables.contains("media_category"))
    #expect(banner.requestValues["media_category"] == ["banner_image"])
    #expect(avatar.requestValues["media_type"] == ["image/png"])
    #expect(banner.requestValues["media_type"] == ["image/png"])
    for record in [avatar, banner] {
      #expect(record.requestValues["command"] == ["INIT", "APPEND", "FINALIZE"])
      #expect(record.transactionID == .omitted)
    }
    let lookup = try #require(registry.reviewed(.xgql439Web2))
    let general = try #require(registry.reviewed(.xgql439Web1))
    #expect(lookup.operationID != general.operationID && lookup.key != general.key)
    #expect(lookup.features?.count == 12)
    let removal = try #require(registry.reviewed(.rweb042Web1))
    #expect(removal.requiredRoots == ["id_str"])
    #expect(removal.requestVariables.isEmpty && removal.transactionID == .required)
    #expect(try removal.variables().count == 13)
    #expect(try registry.require(removal.key) == removal)
  }

  @Test func reviewedVariablesAcceptOnlyDeclaredRequestValues() throws {
    let detail = try #require(EndpointRegistry.bundled.reviewed(.xgql440Web1))
    let variables = try detail.variables(adding: ["focalTweetId": .string("0009007199254740993")])
    #expect(variables["focalTweetId"] == .string("0009007199254740993"))
    #expect(variables["rankingMode"] == .string("Relevance"))
    #expect(variables["cursor"] == nil)
    #expect(throws: ReviewedEndpointError.undeclaredVariable) {
      try detail.variables(adding: ["rankingMode": .string("Recency")])
    }
    #expect(detail.features?["view_counts_everywhere_api_enabled"] == .bool(true))
    #expect(detail.fieldToggles?["withPayments"] == .bool(false))
    let page = try #require(EndpointRegistry.bundled.reviewed(.xWeb03Web1))
    #expect(page.encoding == .document && page.response == .document && page.bearer == .none)
    #expect(try page.variables().isEmpty)
    #expect(page.features == nil)
  }
}

extension ContractTests {
  @Test func translationAdmitsOnlyReviewedPostAndLanguageSegments() throws {
    let record = try #require(EndpointRegistry.bundled.reviewed(.rweb099Web1))
    let url = try record.translationURL(post: "123", language: "zh-cn")
    #expect(record.matchesRuntimeURL(url))
    #expect(
      !record.matchesRuntimeURL(url.appending(queryItems: [URLQueryItem(name: "a", value: "b")])))
    #expect(throws: ReviewedEndpointError.self) {
      try record.translationURL(post: "../", language: "en")
    }
    #expect(throws: ReviewedEndpointError.self) {
      try record.translationURL(post: "123", language: "en),other=Some(x")
    }
  }
}
