import CryptoKit
import Foundation
import ImageIO
import RoostContracts
import RoostCredentials
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostProtocol
import RoostTestSupport
import RoostText
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import RoostLive
@testable import RoostNetworking
@testable import RoostPlatform
@testable import RoostSynthetic

@MainActor struct PollCardCreationPipelineTests {
  @Test(arguments: [2, 3, 4], [6, 90, 1440, 10080])
  func variableDurationsUseAnIndependentTemplateAndKeepEveryMinute(count: Int, minutes: Int)
    async throws
  {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let browser = try #require(f.service.browserProfile(for: owner))
    let input = PollCardInput(labels: (1...count).map { "Option \($0)" }, durationMinutes: minutes)
    let catalog = ReviewedPollCardCatalog()
    let profile = try #require(catalog.profile(input: input, browser: browser))
    #expect(profile.endpoint.key.profileVersion == 4)
    let five = PollCardInput(labels: input.labels, durationMinutes: 5)
    let old = try #require(catalog.profile(input: five, browser: browser))
    #expect(old.endpoint.key.profileVersion == count - 1)
    #expect(throws: PublishingError.unavailable) { try old.body(input) }
    #expect(throws: PublishingError.unavailable) { try profile.body(five) }
    let otherCount = count == 2 ? 3 : 2
    let different = PollCardInput(
      labels: (1...otherCount).map { "Option \($0)" }, durationMinutes: minutes)
    #expect(throws: PublishingError.unavailable) { try profile.body(different) }
    let transport = ScriptedTransport([try response()])
    let result = try await LivePollCardCreator(
      context: LiveRequestContext(
        service: f.service, pipeline: pipeline(transport), webClient: Material())
    ).createCard(input, owner: owner)
    #expect(result.input == input && result.owner == owner)
    let sent = await transport.sent
    #expect(sent.count == 1)
    let fields = try FormEncoder.decode(
      String(decoding: #require(sent.first?.httpBody), as: UTF8.self))
    #expect(fields.map(\.name) == ["card_data"])
    let payload = try JSONDecoder().decode(
      JSONValue.self, from: Data(#require(fields.first).value.utf8))
    #expect(payload.at(["twitter:card"]) == .string("poll\(count)choice_text_only"))
    #expect(payload.at(["twitter:api:api:endpoint"]) == .string("1"))
    #expect(payload.at(["twitter:long:duration_minutes"]) == .integer(Int64(minutes)))
    #expect(payload.objectValue?.count == count + 3)
    for index in input.labels.indices {
      #expect(
        payload.at(["twitter:string:choice\(index + 1)_label"]) == .string(input.labels[index]))
    }
  }

  private struct Material: WebClientMaterialProviding {
    func material(for owner: AccountRef, profile: BrowserProfile) -> WebClientMaterial {
      WebClientMaterial(
        bearer: "SYNTHETIC-WEB", sessionUserID: owner.id.userID,
        scriptURL: URL(string: "https://abs.twimg.com/responsive-web/client-web/main.synthetic.js")!
      )
    }
    func discard(_ account: AccountID) async {}
  }
  private func pipeline(_ transport: ScriptedTransport) throws -> RequestPipeline {
    return RequestPipeline(
      transport: transport, scheduler: try RequestScheduler())
  }
  private func response(
    status: Int = 200, body: String = #"{"status":"OK","card_uri":"card://synthetic-card"}"#,
    headers: [String: String] = [:]
  ) throws -> NetworkResponse {
    NetworkResponse(
      url: try #require(EndpointRegistry.bundled.reviewed(.rweb019Web1)?.baseURL),
      status: status, headers: headers, body: Data(body.utf8))
  }
  private let input = PollCardInput(
    labels: ["A walk + a coffee ☕️", "A book & music 🐦‍⬛"], durationMinutes: 5)

  @Test
  func cardCreationUsesOnlyTheObservedFormAndItsOwnCookieContext() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([try response()])
    let result = try await LivePollCardCreator(
      context: LiveRequestContext(
        service: f.service, pipeline: pipeline(transport), webClient: Material())
    ).createCard(input, owner: owner)
    #expect(result.cardURI == "card://synthetic-card")
    #expect(result.owner == owner && result.input == input)
    let sent = await transport.sent
    #expect(sent.count == 1)
    let request = try #require(sent.first)
    #expect(request.url?.absoluteString == "https://caps.x.com/v2/cards/create.json")
    #expect(request.httpMethod == "POST" && request.url?.query == nil)
    #expect(
      request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer SYNTHETIC-WEB")
    #expect(request.value(forHTTPHeaderField: "x-csrf-token") == "SYNTHETIC-CSRF")
    #expect(request.value(forHTTPHeaderField: "Cookie")?.contains("twid=u%3D100001") == true)
    #expect(request.value(forHTTPHeaderField: "x-client-transaction-id") == nil)
    let fields = try FormEncoder.decode(String(decoding: #require(request.httpBody), as: UTF8.self))
    #expect(fields.map(\.name) == ["card_data"])
    let card = try JSONDecoder().decode(
      JSONValue.self, from: Data(#require(fields.first).value.utf8))
    #expect(
      card
        == .object([
          "twitter:card": .string("poll2choice_text_only"),
          "twitter:api:api:endpoint": .string("1"),
          "twitter:long:duration_minutes": .integer(5),
          "twitter:string:choice1_label": .string(input.labels[0]),
          "twitter:string:choice2_label": .string(input.labels[1]),
        ]))
  }

  @Test func imagePreflightRejectsInvalidIntentAndMissingMaterialWithoutRequests() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([])
    let creator = try LivePollCardCreator(
      context: LiveRequestContext(
        service: f.service, pipeline: pipeline(transport), webClient: Material())
    )
    try await creator.validateChoiceImageCard(
      labels: ["Outside", "Inside"], durationMinutes: 1440, owner: owner)
    await #expect(throws: PublishingError.unavailable) {
      try await creator.validateChoiceImageCard(
        labels: ["Only one"], durationMinutes: 1440, owner: owner)
    }
    await #expect(throws: PublishingError.unavailable) {
      try await creator.validateChoiceImageCard(
        labels: ["Outside", "Inside"], durationMinutes: 1, owner: owner)
    }
    let missing = try LivePollCardCreator(
      context: LiveRequestContext(
        service: f.service, pipeline: pipeline(transport), webClient: nil)
    )
    await #expect(throws: PublishingError.unavailable) {
      try await missing.validateChoiceImageCard(
        labels: ["Outside", "Inside"], durationMinutes: 1440, owner: owner)
    }
    #expect(await transport.sent.isEmpty)
  }

  @Test func missingWebClientStopsEvenAnEnabledRequest() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([])
    await #expect(throws: PublishingError.unavailable) {
      try await LivePollCardCreator(
        context: LiveRequestContext(
          service: f.service, pipeline: pipeline(transport), webClient: nil)
      ).createCard(input, owner: owner)
    }
    #expect(await transport.sent.isEmpty)
  }

  @Test
  func threeChoicesUseTheirOwnTemplateAndKeepEveryLabel() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let browser = try #require(f.service.browserProfile(for: owner))
    let three = PollCardInput(labels: input.labels + ["Tea & a film 🍵"], durationMinutes: 5)
    let catalog = ReviewedPollCardCatalog()
    let twoProfile = try #require(catalog.profile(input: input, browser: browser))
    let threeProfile = try #require(catalog.profile(input: three, browser: browser))
    #expect(twoProfile.endpoint.key.profileVersion == 1)
    #expect(threeProfile.endpoint.key.profileVersion == 2)
    #expect(throws: PublishingError.unavailable) { try twoProfile.body(three) }
    #expect(throws: PublishingError.unavailable) { try threeProfile.body(input) }
    let transport = ScriptedTransport([try response()])
    let card = try await LivePollCardCreator(
      context: LiveRequestContext(
        service: f.service, pipeline: pipeline(transport), webClient: Material())
    ).createCard(three, owner: owner)
    #expect(card.input == three && card.owner == owner)
    let sent = await transport.sent
    #expect(sent.count == 1)
    let fields = try FormEncoder.decode(
      String(decoding: #require(sent.first?.httpBody), as: UTF8.self))
    #expect(fields.map(\.name) == ["card_data"])
    let payload = try JSONDecoder().decode(
      JSONValue.self, from: Data(#require(fields.first).value.utf8))
    #expect(
      payload
        == .object([
          "twitter:card": .string("poll3choice_text_only"),
          "twitter:api:api:endpoint": .string("1"),
          "twitter:long:duration_minutes": .integer(5),
          "twitter:string:choice1_label": .string(three.labels[0]),
          "twitter:string:choice2_label": .string(three.labels[1]),
          "twitter:string:choice3_label": .string(three.labels[2]),
        ]))
  }

  @Test func unsupportedFiveChoiceInputNeverFallsBackToEnabledTemplates() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([])
    let five = PollCardInput(
      labels: input.labels + ["Third option", "Fourth option", "Fifth option"], durationMinutes: 5)
    await #expect(throws: PublishingError.unavailable) {
      try await LivePollCardCreator(
        context: LiveRequestContext(
          service: f.service, pipeline: pipeline(transport), webClient: Material())
      ).createCard(five, owner: owner)
    }
    #expect(await transport.sent.isEmpty)
  }

  @Test
  func fourChoicesUseTheirOwnTemplateWithoutDroppingTheLastLabel() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let browser = try #require(f.service.browserProfile(for: owner))
    let four = PollCardInput(
      labels: input.labels + ["Quiet", "Rain & rhythm 🎧"], durationMinutes: 5)
    let catalog = ReviewedPollCardCatalog()
    let profile = try #require(catalog.profile(input: four, browser: browser))
    #expect(profile.endpoint.key.profileVersion == 3)
    for count in [2, 3] {
      let shorter = PollCardInput(labels: Array(four.labels.prefix(count)), durationMinutes: 5)
      let old = try #require(catalog.profile(input: shorter, browser: browser))
      #expect(throws: PublishingError.unavailable) { try old.body(four) }
      #expect(throws: PublishingError.unavailable) { try profile.body(shorter) }
    }
    let transport = ScriptedTransport([try response()])
    let result = try await LivePollCardCreator(
      context: LiveRequestContext(
        service: f.service, pipeline: pipeline(transport), webClient: Material())
    ).createCard(four, owner: owner)
    #expect(result.input == four && result.owner == owner)
    let sent = await transport.sent
    #expect(sent.count == 1)
    let fields = try FormEncoder.decode(
      String(decoding: #require(sent.first?.httpBody), as: UTF8.self))
    #expect(fields.map(\.name) == ["card_data"])
    let payload = try JSONDecoder().decode(
      JSONValue.self, from: Data(#require(fields.first).value.utf8))
    #expect(
      payload
        == .object([
          "twitter:card": .string("poll4choice_text_only"),
          "twitter:api:api:endpoint": .string("1"),
          "twitter:long:duration_minutes": .integer(5),
          "twitter:string:choice1_label": .string(four.labels[0]),
          "twitter:string:choice2_label": .string(four.labels[1]),
          "twitter:string:choice3_label": .string(four.labels[2]),
          "twitter:string:choice4_label": .string(four.labels[3]),
        ]))
  }

  @Test func unsupportedInputsStopBeforeSendingAnything() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([])
    let creator = try LivePollCardCreator(
      context: LiveRequestContext(
        service: f.service, pipeline: pipeline(transport), webClient: Material())
    )
    for input in [
      PollCardInput(labels: [], durationMinutes: 5),
      PollCardInput(labels: ["One"], durationMinutes: 5),
      PollCardInput(labels: ["One", "Two", "Three", "Four", "Five"], durationMinutes: 5),
      PollCardInput(labels: [" ", "Two"], durationMinutes: 5),
      PollCardInput(labels: ["A\nB", "Two"], durationMinutes: 5),
      PollCardInput(labels: [String(repeating: "x", count: 4097), "Two"], durationMinutes: 5),
      PollCardInput(labels: ["One", "Two"], durationMinutes: 0),
      PollCardInput(labels: ["One", "Two"], durationMinutes: 4),
      PollCardInput(labels: ["One", "Two"], durationMinutes: 10081),
      PollCardInput(labels: ["One", "Two"], durationMinutes: Int.max),
    ] {
      await #expect(throws: PublishingError.unavailable) {
        try await creator.createCard(input, owner: owner)
      }
    }
    #expect(await transport.sent.isEmpty)
  }

  @Test(arguments: [201, 302, 403, 429, 500])
  func refusedOrUnexpectedResponsesAreNeverRetried(status: Int) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([
      try response(
        status: status,
        headers: status == 302 ? ["location": "https://x.com/unrelated"] : [:]), try response(),
    ])
    await #expect(throws: (any Error).self) {
      try await LivePollCardCreator(
        context: LiveRequestContext(
          service: f.service, pipeline: pipeline(transport), webClient: Material())
      ).createCard(input, owner: owner)
    }
    #expect(await transport.sent.count == 1)
  }

  @Test func anAmbiguousTransportFailureIsNotReplayed() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([])
    await #expect(throws: (any Error).self) {
      try await LivePollCardCreator(
        context: LiveRequestContext(
          service: f.service, pipeline: pipeline(transport), webClient: Material())
      ).createCard(input, owner: owner)
    }
    #expect(await transport.sent.count == 1)
  }

  @Test func cancellationBeforeDispatchSendsNothing() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([])
    let creator = try LivePollCardCreator(
      context: LiveRequestContext(
        service: f.service, pipeline: pipeline(transport), webClient: Material())
    )
    let task = Task { try await creator.createCard(input, owner: owner) }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(await transport.sent.isEmpty)
  }

  @Test func aChallengeReturnsWithoutWaitingOrReplaying() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([
      try response(
        status: 403, body: "<html>Challenge</html>",
        headers: ["cf-mitigated": "challenge", "content-type": "text/html"]), try response(),
    ])
    await #expect(throws: (any Error).self) {
      try await LivePollCardCreator(
        context: LiveRequestContext(
          service: f.service, pipeline: pipeline(transport), webClient: Material())
      )
      .createCard(input, owner: owner)
    }
    #expect(await transport.sent.count == 1)
  }

  @Test func malformedOKNeverReturnsACard() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([try response(body: #"{"status":"OK","card_uri":""}"#)])
    await #expect(throws: (any Error).self) {
      try await LivePollCardCreator(
        context: LiveRequestContext(
          service: f.service, pipeline: pipeline(transport), webClient: Material())
      ).createCard(input, owner: owner)
    }
    #expect(await transport.sent.count == 1)
  }
}

@MainActor struct PollPostPublishingTests {
  private struct Material: WebClientMaterialProviding {
    func material(for owner: AccountRef, profile: BrowserProfile) -> WebClientMaterial {
      WebClientMaterial(
        bearer: "SYNTHETIC-WEB", sessionUserID: owner.id.userID,
        scriptURL: URL(string: "https://abs.twimg.com/responsive-web/client-web/main.synthetic.js")!
      )
    }
    func discard(_ account: AccountID) async {}
  }
  private func card(owner: AccountRef) throws -> CreatedPollCard {
    CreatedPollCard(
      creation: try PollCardCreation.decode(
        .object([
          "status": .string("OK"), "card_uri": .string("card://synthetic-card"),
        ]), httpStatus: 200),
      input: PollCardInput(labels: ["Outside", "Inside"], durationMinutes: 5), owner: owner)
  }
  private func publisher(
    _ f: Fixture, _ transport: ScriptedTransport,
    catalog: ReviewedPublishingCatalog? = ReviewedPublishingCatalog()
  ) throws -> LivePostPublisher {
    let pipeline =
      RequestPipeline(
        transport: transport, scheduler: try RequestScheduler())
    return LivePostPublisher(
      context: LiveRequestContext(
        service: f.service, pipeline: pipeline, challenges: ChallengeCoordinator(),
        webClient: Material(),
        transactions: BrowserMaterialCache(
          generator: SyntheticTransactions(fetches: MaterialFetches()))),
      catalog: catalog
    )
  }
  private func response(cardURI: String? = "card://synthetic-card", wrapped: Bool = false) throws
    -> NetworkResponse
  {
    var post: [String: JSONValue] = ["rest_id": .string("synthetic-post")]
    if let cardURI { post["card"] = .object(["legacy": .object(["url": .string(cardURI)])]) }
    let result: JSONValue = wrapped ? .object(["tweet": .object(post)]) : .object(post)
    let payload: JSONValue = .object([
      "data": .object([
        "create_tweet": .object([
          "tweet_results": .object(["result": result])
        ])
      ])
    ])
    return NetworkResponse(
      url: try #require(EndpointRegistry.bundled.reviewed(.xgql317Web2)?.baseURL),
      status: 200, body: try JSONEncoder().encode(payload))
  }

  @Test(arguments: [
    "create-poll-synthetic", "create-poll-roost", "create-poll-missing-card",
    "create-poll-wrong-card",
  ])
  func pollConfirmationFixturesKeepCardCreationSeparateFromPublication(name: String) async throws {
    let file = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/PollPublishing"))
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: file))
    let creation = try PollCardCreation.decode(
      #require(fixture.at(["payload", "cardCreation"])), httpStatus: 200)
    let publication = try #require(fixture.at(["payload", "publication"]))
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let created = CreatedPollCard(
      creation: creation,
      input: PollCardInput(labels: ["Outside", "Inside"], durationMinutes: 5), owner: owner)
    let transport = ScriptedTransport([
      NetworkResponse(
        url: try #require(EndpointRegistry.bundled.reviewed(.xgql317Web2)?.baseURL),
        status: 200, body: try JSONEncoder().encode(publication))
    ])
    if name == "create-poll-synthetic" || name == "create-poll-roost" {
      let postID = try #require(
        publication.at(["data", "create_tweet", "tweet_results", "result", "rest_id"])?.stringValue)
      #expect(
        try await publisher(f, transport).createPoll(text: "Question?", card: created, owner: owner)
          == PostIdentity(postID: postID))
    } else {
      await #expect(throws: (any Error).self) {
        try await publisher(f, transport).createPoll(text: "Question?", card: created, owner: owner)
      }
    }
    #expect(await transport.sent.count == 1)
  }

  @Test(arguments: [false, true])
  func pollProfileConfirmsTheRequestedCardAndKeepsThePlainProfileSeparate(wrapped: Bool)
    async throws
  {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([try response(wrapped: wrapped)])
    let publisher = try publisher(f, transport)
    try await publisher.validatePollPublishing(owner: owner)
    #expect(await transport.sent.isEmpty)
    #expect(
      try await publisher.createPoll(
        text: "A question? 茶 or coffee?", card: card(owner: owner), owner: owner)
        == PostIdentity(postID: "synthetic-post"))
    let request = try #require(await transport.sent.first)
    #expect(await transport.sent.count == 1)
    let body = try JSONDecoder().decode(JSONValue.self, from: #require(request.httpBody))
    let record = try #require(EndpointRegistry.bundled.reviewed(.xgql317Web2))
    #expect(body.at(["queryId"]) == record.operationID.map(JSONValue.string))
    #expect(body.at(["variables", "card_uri"]) == .string("card://synthetic-card"))
    #expect(body.at(["variables", "tweet_text"]) == .string("A question? 茶 or coffee?"))
    #expect(
      body.at(["variables", "semantic_annotation_options", "source"]) == .string("UniversalLink"))
    #expect(
      body.at(["variables", "media"])
        == .object(["media_entities": .array([]), "possibly_sensitive": .bool(false)]))
    #expect(
      body.at(["variables"])?.objectValue?.keys.sorted() == [
        "card_uri", "disallowed_reply_options", "media", "semantic_annotation_ids",
        "semantic_annotation_options", "tweet_text",
      ])
    #expect(body.at(["features"]) == record.features.map(JSONValue.object))
    #expect(request.value(forHTTPHeaderField: "x-client-transaction-id") != nil)
    let browser = try #require(f.service.browserProfile(for: owner))
    let plain = try #require(ReviewedPublishingCatalog().create(browser: browser))
    #expect(plain.endpoint.key.profileVersion == 1)
    #expect(throws: ReviewedEndpointError.undeclaredVariable) {
      try plain.payload(["card_uri": .string("card://synthetic-card")])
    }
  }

  @Test(arguments: ["other-account", "other-session"])
  func aCardCannotCrossItsCreatingOwner(change: String) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let different = AccountRef(
      id: change == "other-account" ? AccountID(userID: "100002") : owner.id,
      sessionGeneration: change == "other-session"
        ? owner.sessionGeneration + 1 : owner.sessionGeneration)
    let transport = ScriptedTransport([])
    await #expect(throws: OwnershipError.self) {
      try await publisher(f, transport).createPoll(
        text: "Question?", card: card(owner: different), owner: owner)
    }
    #expect(await transport.sent.isEmpty)
  }

  @Test func missingCapabilityRefusesBeforeAnyDispatch() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([])
    for publisher in [
      try publisher(f, transport, catalog: nil)
    ] {
      await #expect(throws: PublishingError.unavailable) {
        try await publisher.validatePollPublishing(owner: owner)
      }
      await #expect(throws: PublishingError.unavailable) {
        try await publisher.createPoll(text: "Question?", card: card(owner: owner), owner: owner)
      }
    }
    #expect(await transport.sent.isEmpty)
  }

  @Test
  func anImageCardCannotUseTheTextPublishingProfile() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let imageCard = CreatedPollCard(
      creation: try PollCardCreation.decode(
        .object([
          "status": .string("OK"), "card_uri": .string("card://synthetic-image"),
        ]), httpStatus: 200),
      input: PollCardInput(
        labels: ["Outside", "Inside"], durationMinutes: 1440,
        choiceImageMediaIDs: ["synthetic-upload-one", "synthetic-upload-two"]), owner: owner)
    let transport = ScriptedTransport([])
    await #expect(throws: PublishingError.unavailable) {
      try await publisher(f, transport).createPoll(
        text: "A walk today?", card: imageCard, owner: owner)
    }
    #expect(await transport.sent.isEmpty)
  }

  @Test
  func explicitImagePublishingUsesOnlyItsOwnGatedProfile() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let imageCard = CreatedPollCard(
      creation: try PollCardCreation.decode(
        .object([
          "status": .string("OK"), "card_uri": .string("card://synthetic-card"),
        ]), httpStatus: 200),
      input: PollCardInput(
        labels: ["Outside", "Inside"], durationMinutes: 1440,
        choiceImageMediaIDs: ["synthetic-upload-one", "synthetic-upload-two"]), owner: owner)
    let transport = ScriptedTransport([try response()])
    let publisher = try publisher(f, transport)
    try await publisher.validateChoiceImagePollPublishing(owner: owner)
    #expect(await transport.sent.isEmpty)
    #expect(
      try await publisher.createChoiceImagePoll(
        text: "A walk today?", card: imageCard, owner: owner)
        == PostIdentity(postID: "synthetic-post"))
    let request = try #require(await transport.sent.first)
    let body = try JSONDecoder().decode(JSONValue.self, from: #require(request.httpBody))
    let record = try #require(EndpointRegistry.bundled.reviewed(.xgql317Web3))
    #expect(body.at(["variables", "card_uri"]) == .string(imageCard.cardURI))
    #expect(body.at(["features"]) == record.features.map(JSONValue.object))
    #expect(body.at(["queryId"]) == record.operationID.map(JSONValue.string))
    #expect(request.value(forHTTPHeaderField: "x-client-transaction-id") != nil)
    #expect(await transport.sent.count == 1)
  }

  @Test(arguments: [Optional<String>.none, "card://different-card"])
  func aPostIDWithoutTheRequestedCardRemainsUnconfirmed(uri: String?) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([try response(cardURI: uri), try response()])
    await #expect(throws: (any Error).self) {
      try await publisher(f, transport).createPoll(
        text: "Question?", card: card(owner: owner), owner: owner)
    }
    #expect(await transport.sent.count == 1)
  }

  @Test func missingOrOversizedQuestionStopsBeforeSending() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([])
    for text in ["", " ", String(repeating: "x", count: 281)] {
      await #expect(throws: PublishingError.unavailable) {
        try await publisher(f, transport).createPoll(
          text: text, card: card(owner: owner), owner: owner)
      }
    }
    #expect(await transport.sent.isEmpty)
  }
}

@MainActor struct PollVotePipelineTests {
  private struct Material: WebClientMaterialProviding {
    func material(for owner: AccountRef, profile: BrowserProfile) -> WebClientMaterial {
      WebClientMaterial(
        bearer: "SYNTHETIC-WEB", sessionUserID: owner.id.userID,
        scriptURL: URL(string: "https://abs.twimg.com/responsive-web/client-web/main.synthetic.js")!
      )
    }
    func discard(_ account: AccountID) async {}
  }
  private func poll(
    _ count: Int = 2, api: String = "capi://passthrough/1", images: Bool = false
  ) -> PostPoll {
    PostPoll(
      id: "card://synthetic-poll",
      choices: (1...count).map {
        .init(
          id: "choice\($0)", label: "Option \($0)",
          image: images
            ? .init(
              url: URL(string: "https://example.invalid/choice\($0).png")!,
              width: 160, height: 160, alt: nil) : nil)
      }, endsAt: .distantFuture,
      countsAreFinal: false,
      name: images ? "1906814671912599552:poll_choice_images" : "poll\(count)choice_text_only",
      api: api, selectionIsValid: true)
  }
  private func confirmed(_ count: Int, selected: Int, images: Bool = false) throws -> Data {
    func string(_ value: String) -> JSONValue {
      .object(["type": .string("STRING"), "string_value": .string(value)])
    }
    var bindings: [String: JSONValue] = [
      "api": string("capi://passthrough/1"),
      "card_url": string("https://example.invalid/poll"),
      "selected_choice": string(String(selected)),
      "counts_are_final": .object(["type": .string("BOOLEAN"), "boolean_value": .bool(false)]),
    ]
    for i in 1...count {
      bindings["choice\(i)_label"] = string("Option \(i)")
      bindings["choice\(i)_count"] = string(String(i == selected ? 4 : 2))
      if images {
        bindings["choice\(i)_image_large"] = .object([
          "type": .string("IMAGE"),
          "image_value": .object([
            "url": .string("https://example.invalid/choice\(i).png"),
            "width": .integer(160), "height": .integer(160),
          ]),
        ])
      }
    }
    if images { bindings["choice_count"] = string(String(count)) }
    return try JSONEncoder().encode(
      JSONValue.object([
        "card": .object([
          "url": .string("card://synthetic-poll"),
          "name": .string(
            images ? "1906814671912599552:poll_choice_images" : "poll\(count)choice_text_only"),
          "binding_values": .object(bindings),
        ])
      ]))
  }
  private let url = URL(string: "https://caps.x.com/v2/capi/passthrough/1")!
  private func voter(_ service: AccountService, transport: ScriptedTransport) throws
    -> LivePollVotes
  {
    LivePollVotes(
      context: LiveRequestContext(
        service: service,
        pipeline: RequestPipeline(
          transport: transport,
          scheduler: try RequestScheduler()), webClient: Material())
    )
  }
  @Test(arguments: [2, 3, 4], [false, true])
  func sendsExactFormOnceAndUsesConfirmedCounts(_ count: Int, images: Bool) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([
      NetworkResponse(
        url: url, status: 200, body: try confirmed(count, selected: count, images: images))
    ])
    let result = try await voter(f.service, transport: transport).vote(
      .init("choice\(count)"),
      in: poll(count, images: images), post: .init(postID: "90071992547409931234"), owner: owner)
    let sent = await transport.sent
    #expect(sent.count == 1 && sent[0].url == url && sent[0].httpMethod == "POST")
    let fields = try FormEncoder.decode(String(decoding: #require(sent[0].httpBody), as: UTF8.self))
    let values = Dictionary(uniqueKeysWithValues: fields.map { ($0.name, $0.value) })
    #expect(
      values == [
        "twitter:long:original_tweet_id": "90071992547409931234",
        "twitter:string:card_uri": "card://synthetic-poll",
        "twitter:string:cards_platform": "Web-12",
        "twitter:string:response_card_name": images
          ? "1906814671912599552:poll_choice_images" : "poll\(count)choice_text_only",
        "twitter:string:selected_choice": String(count),
      ])
    #expect(
      sent[0].value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
    #expect(sent[0].value(forHTTPHeaderField: "Authorization") == "Bearer SYNTHETIC-WEB")
    #expect(sent[0].value(forHTTPHeaderField: "x-csrf-token") == "SYNTHETIC-CSRF")
    #expect(sent[0].value(forHTTPHeaderField: "x-client-transaction-id") == nil)
    #expect(result.selectedChoiceID == "choice\(count)" && result.totalVotes == count * 2 + 2)
    #expect(result.choices.map(\.image) == poll(count, images: images).choices.map(\.image))
  }
  @Test(arguments: [200, 302, 403, 429, 500], [false, true])
  func unconfirmedOrRedirectedResponsesAreNeverRetried(_ status: Int, images: Bool) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([
      NetworkResponse(
        url: url, status: status,
        headers: ["location": "https://example.invalid/redirect"], body: Data("{}".utf8))
    ])
    await #expect(throws: (any Error).self) {
      try await voter(f.service, transport: transport).vote(
        .init("choice1"), in: poll(images: images),
        post: .init(postID: "synthetic-post"), owner: owner)
    }
    #expect(await transport.sent.count == 1)
  }
  @Test func unreviewedAPIUnknownChoiceAndReplacedOwnerNeverSend() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ScriptedTransport([])
    for api in ["https://example.invalid/collect", "capi://passthrough/2", ""] {
      await #expect(throws: PollVoteError.unavailable) {
        try await voter(f.service, transport: transport).vote(
          .init("choice1"), in: poll(api: api),
          post: .init(postID: "synthetic-post"), owner: owner)
      }
    }
    await #expect(throws: PollVoteError.unknownChoice) {
      try await voter(f.service, transport: transport).vote(
        .init("choice3"), in: poll(),
        post: .init(postID: "synthetic-post"), owner: owner)
    }
    let old = AccountRef(id: owner.id, sessionGeneration: owner.sessionGeneration + 1)
    await #expect(throws: PollVoteError.unavailable) {
      try await voter(f.service, transport: transport).vote(
        .init("choice1"), in: poll(),
        post: .init(postID: "synthetic-post"), owner: old)
    }
    #expect(await transport.sent.isEmpty)
  }
}
