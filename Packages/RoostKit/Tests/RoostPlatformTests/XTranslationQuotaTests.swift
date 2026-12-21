import Foundation
import RoostDomain
import RoostIdentity
import RoostNetworking
import Testing

@testable import RoostLive

struct XTranslationQuotaTests {
  private let now = Date(timeIntervalSince1970: 1_700_000_000)

  @Test func observationsIncludeBothErrorFormatsAndRetryDates() throws {
    let url = try #require(URL(string: "https://example.invalid/"))
    for (status, body, retry, seconds) in [
      (429, "", "120", 120),
      (200, #"{"errors":[{"code":88}]}"#, "Tue, 14 Nov 2023 22:14:20 GMT", 60),
      (200, "{}\n" + #"{"error":{"code":88}}"#, "1", 1),
    ] {
      let sample = LivePostTranslator.observation(
        NetworkResponse(
          url: url, status: status, headers: ["Retry-After": retry, "X-Rate-Limit-Remaining": "3"],
          body: Data(body.utf8), responseReceivedAt: now))
      #expect(sample.limited)
      #expect(sample.remaining == 3)
      #expect(sample.retry == now.addingTimeInterval(Double(seconds)))
    }
    let harmless = LivePostTranslator.observation(
      NetworkResponse(
        url: url, status: 200, body: Data(#"{"translation":"88","id_str":"888"}"#.utf8)))
    #expect(!harmless.limited)
  }

  @Test func quotaWindowIsMonotoneAndExpires() {
    var budget = XTranslationBudget()
    let reset = now.addingTimeInterval(200)
    for (remaining, ahead) in [(50, 5), (49, 3), (25, 3), (24, 1), (10, 1), (9, 0), (5, 0), (4, 0)]
    {
      budget.observe(
        limit: 100, remaining: remaining, reset: reset, retry: nil, limited: false, now: now)
      #expect(budget.ahead == ahead)
    }
    budget.observe(limit: 100, remaining: 95, reset: reset, retry: nil, limited: false, now: now)
    #expect(budget.remaining == 4)
    budget.observe(
      limit: 100, remaining: 99, reset: reset.addingTimeInterval(200), retry: nil, limited: false,
      now: now)
    budget.observe(limit: 100, remaining: 0, reset: reset, retry: nil, limited: true, now: now)
    #expect(budget.remaining == 99 && budget.blockedUntil == nil)
    #expect(budget.current(at: reset.addingTimeInterval(200)).remaining == nil)
  }

  @Test func cooldownTakesLaterHintAndBacksOffWithoutHints() {
    var budget = XTranslationBudget()
    budget.observe(limit: nil, remaining: nil, reset: nil, retry: nil, limited: true, now: now)
    #expect(budget.blockedUntil == now.addingTimeInterval(60))
    budget.observe(
      limit: nil, remaining: nil, reset: nil, retry: nil, limited: true,
      now: now.addingTimeInterval(60))
    #expect(budget.blockedUntil == now.addingTimeInterval(180))
    budget.observe(
      limit: nil, remaining: 0, reset: now.addingTimeInterval(300),
      retry: now.addingTimeInterval(450), limited: true, now: now)
    #expect(budget.blockedUntil == now.addingTimeInterval(450))
    #expect(budget.current(at: now.addingTimeInterval(451)).blockedUntil == nil)
  }

  @Test func reservePersistsPerAccountAndServiceAndManualCanUseIt() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let owner = AccountRef(id: AccountID(userID: "first"), sessionGeneration: 1)
    var request = PostTranslationRequest(
      owner: owner, post: .init(postID: "1"), textRevision: "a", target: "en")
    let quota = XTranslationQuota(file: file)
    let reset = Date.now.addingTimeInterval(120)
    try await quota.acquire(request)
    await quota.release(
      request,
      budget: .init(
        limit: 100, remaining: 4, reset: reset, retry: nil, limited: false, received: .now))
    let restored = XTranslationQuota(file: file)
    #expect(
      await restored.budget(for: owner.id, provider: Translation.stratoProvider).remaining == nil)
    #expect(
      await restored.budget(for: AccountID(userID: "other"), provider: Translation.xProvider)
        .remaining == nil)
    request.priority = .visible
    await #expect(throws: PostTranslationError.cooldown(until: reset)) {
      try await restored.acquire(request)
    }
    request.priority = .manual
    try await restored.acquire(request)
    await restored.release(
      request,
      budget: .init(
        limit: 100, remaining: 0, reset: reset, retry: nil, limited: false, received: .now))
    let blocked = XTranslationQuota(file: file)
    await #expect(throws: PostTranslationError.cooldown(until: reset)) {
      try await blocked.acquire(request)
    }
    await blocked.removeAccount(owner.id)
    #expect(await blocked.budget(for: owner.id, provider: Translation.xProvider).remaining == nil)
  }
}

extension XTranslationQuotaTests {
  @Test func upgradedSelectionsAndIndependentChoicesSurviveRoundTrip() throws {
    let cloud = CloudTranslationService(name: "Service", kind: .deepL)
    let legacy = TranslationServiceConfiguration(selection: .cloud(cloud.id), services: [cloud])
    var config = try JSONDecoder().decode(
      TranslationServiceConfiguration.self, from: JSONEncoder().encode(legacy))
    #expect(config.automatic == .cloud(cloud.id))
    #expect(config.manual == .cloud(cloud.id))
    #expect(config.articleProviderKey == cloud.providerKey)
    config.automatic = .x
    #expect(config.manual == .cloud(cloud.id))
    #expect(config.articleProviderKey == Translation.deviceArticleProvider)
    config.manual = .strato
    let saved = try JSONDecoder().decode(
      TranslationServiceConfiguration.self, from: JSONEncoder().encode(config))
    #expect(saved.manual == .strato && saved.automatic == .x)
    #expect(TranslationServiceConfiguration.default.automatic == .strato)
    #expect(TranslationServiceConfiguration.default.manual == .x)
  }

  @Test func queuedRepliesCanBeCancelledAndNeverStartDuringCooldown() async throws {
    let quota = XTranslationQuota()
    let account = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)
    var row = PostTranslationRequest(
      owner: account, post: .init(postID: "1"), textRevision: "1", target: "en")
    row.isReply = true
    row.priority = .visible
    let reply = row
    try await quota.acquire(reply)
    let cancelled = Task { try await quota.acquire(reply) }
    cancelled.cancel()
    await #expect(throws: PostTranslationError.failed) { try await cancelled.value }
    let waiting = Task { try await quota.acquire(reply) }
    let until = Date.now.addingTimeInterval(60)
    await quota.release(
      reply,
      budget: .init(
        limit: nil, remaining: nil, reset: until, retry: nil, limited: true, received: .now))
    await #expect(throws: PostTranslationError.cooldown(until: until)) { try await waiting.value }
  }
}
