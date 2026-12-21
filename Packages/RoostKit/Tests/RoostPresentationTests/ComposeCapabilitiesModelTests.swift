import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

/// A reader whose answers the test releases one by one, in any order.
private actor ScriptedLimitsReader: ComposeCapabilitiesReading {
  private var waiting:
    [(owner: AccountRef, reply: CheckedContinuation<ComposeCapabilityInputs, any Error>)] = []
  private(set) var calls = 0

  func read(owner: AccountRef) async throws -> ComposeCapabilityInputs {
    calls += 1
    return try await withCheckedThrowingContinuation { waiting.append((owner, $0)) }
  }

  func pending() -> Int { waiting.count }

  func answer(
    _ index: Int, with config: [String: JSONValue] = [:], claims: ComposeAccountClaims = .none
  ) {
    let call = waiting[index]
    call.reply.resume(
      returning: ComposeCapabilityInputs(
        owner: call.owner, claims: claims, config: ComposeFeatureConfig(values: config)))
  }

  func fail(_ index: Int, with error: any Error) { waiting[index].reply.resume(throwing: error) }
}

/// Always answers for `answerFor`, whoever asked.
private struct WrongOwnerReader: ComposeCapabilitiesReading {
  let answerFor: AccountRef
  func read(owner: AccountRef) async throws -> ComposeCapabilityInputs {
    ComposeCapabilityInputs(
      owner: answerFor, claims: ComposeAccountClaims(claimIDs: ["premium-plus"], resourceIDs: []),
      config: ComposeFeatureConfig(values: [:]))
  }
}

private actor WaitLog {
  private(set) var waits: [Duration] = []
  func append(_ duration: Duration) { waits.append(duration) }
}

private struct ReadFailed: Error {}

/// Reading the posting account's limits: one owner, reuse, spacing, failures that keep the last
/// result, and late answers that are dropped.
@MainActor
struct ComposeCapabilitiesModelTests {
  private let owner = AccountRef(id: AccountID(userID: "fixture-reader"), sessionGeneration: 1)
  private let other = AccountRef(id: AccountID(userID: "fixture-other"), sessionGeneration: 1)

  private final class TestClock {
    var instant = ContinuousClock.now
    var date = Date(timeIntervalSince1970: 4_102_444_800)
  }

  private func model(
    _ reader: ScriptedLimitsReader, owner: AccountRef, clock: TestClock
  ) -> ComposeCapabilitiesModel {
    ComposeCapabilitiesModel(
      source: reader, owner: owner, now: { clock.date }, clock: { clock.instant },
      sleep: { _ in })
  }

  private func waitFor(_ condition: () async -> Bool) async {
    for _ in 0..<2_000 {
      if await condition() { return }
      await Task.yield()
    }
    Issue.record("condition not reached")
  }

  @Test func theFirstOpenReadsAndShowsTheResultWithItsTime() async {
    let reader = ScriptedLimitsReader()
    let clock = TestClock()
    let limits = model(reader, owner: owner, clock: clock)
    #expect(limits.state == .neverRead && limits.isAvailable)
    limits.open()
    #expect(limits.state == .reading(previous: nil))
    await waitFor { await reader.pending() == 1 }
    await reader.answer(0, with: ["media_async_upload_max_video_duration": .integer(1_200)])
    await waitFor { !limits.state.isReading }
    let record = limits.state.record
    #expect(record?.readAt == clock.date)
    #expect(record?.capabilities.maximumTextLength == 280)
    #expect(record?.capabilities.maximumVideoDuration == .seconds(1_200))
    #expect(!(record?.capabilities.hasExtendedLimits ?? true))
  }

  @Test func reopeningSoonReusesTheResultAndRefreshReadsAgain() async {
    let reader = ScriptedLimitsReader()
    let clock = TestClock()
    let limits = model(reader, owner: owner, clock: clock)
    limits.open()
    await waitFor { await reader.pending() == 1 }
    await reader.answer(0)
    await waitFor { !limits.state.isReading }
    clock.instant += .seconds(60)
    limits.open()
    #expect(!limits.state.isReading)
    #expect(await reader.calls == 1)

    // A refresh reads again, and taps while it runs do not add requests.
    clock.date += 60
    limits.refresh()
    limits.refresh()
    limits.open()
    await waitFor { await reader.pending() == 2 }
    await reader.answer(1)
    await waitFor { !limits.state.isReading }
    #expect(await reader.calls == 2)
    #expect(limits.state.record?.readAt == clock.date)

    // After the reuse interval, opening reads again.
    clock.instant += ComposeCapabilitiesModel.reuseInterval
    limits.open()
    #expect(limits.state.isReading)
    await waitFor { await reader.pending() == 3 }
    await reader.answer(2)
    await waitFor { !limits.state.isReading }
  }

  @Test func readsAreSpacedByTheMinimumInterval() async {
    let reader = ScriptedLimitsReader()
    let clock = TestClock()
    let log = WaitLog()
    let limits = ComposeCapabilitiesModel(
      source: reader, owner: owner, now: { clock.date }, clock: { clock.instant },
      sleep: { await log.append($0) })
    limits.open()
    await waitFor { await reader.pending() == 1 }
    await reader.answer(0)
    await waitFor { !limits.state.isReading }
    clock.instant += .seconds(2)
    limits.refresh()
    await waitFor { await reader.pending() == 2 }
    await reader.answer(1)
    await waitFor { !limits.state.isReading }
    #expect(await log.waits == [.seconds(3)])
  }

  @Test func aFailedRefreshKeepsTheLastTrustedResult() async {
    let reader = ScriptedLimitsReader()
    let clock = TestClock()
    let limits = model(reader, owner: owner, clock: clock)
    limits.open()
    await waitFor { await reader.pending() == 1 }
    await reader.answer(0)
    await waitFor { !limits.state.isReading }
    let trusted = limits.state.record
    #expect(trusted != nil)

    limits.refresh()
    #expect(limits.state == .reading(previous: trusted))
    await waitFor { await reader.pending() == 2 }
    await reader.fail(1, with: ComposeCapabilitiesError.configurationUnrecognized)
    await waitFor { !limits.state.isReading }
    #expect(limits.state == .failed(.configurationUnrecognized, previous: trusted))
    #expect(limits.state.record == trusted)

    // Retrying after a failure reads again and replaces the failure.
    limits.refresh()
    await waitFor { await reader.pending() == 3 }
    await reader.fail(2, with: ReadFailed())
    await waitFor { !limits.state.isReading }
    #expect(limits.state.failure == .request(.transport))
    #expect(limits.state.record == trusted)
  }

  @Test func aFailureBeforeAnyResultHasNothingToKeep() async {
    let reader = ScriptedLimitsReader()
    let limits = model(reader, owner: owner, clock: TestClock())
    limits.open()
    await waitFor { await reader.pending() == 1 }
    await reader.fail(0, with: ComposeCapabilitiesError.claimsUnrecognized)
    await waitFor { !limits.state.isReading }
    #expect(limits.state == .failed(.claimsUnrecognized, previous: nil))
  }

  @Test func aLateAnswerForTheAccountLeftBehindNeverReachesTheNewOne() async {
    let reader = ScriptedLimitsReader()
    let clock = TestClock()
    let first = model(reader, owner: owner, clock: clock)
    first.open()
    await waitFor { await reader.pending() == 1 }

    // The editor now writes as the other account: its own model, its own read.
    let second = model(reader, owner: other, clock: clock)
    first.invalidate()
    second.open()
    await waitFor { await reader.pending() == 2 }
    await reader.answer(
      1, with: [:],
      claims: ComposeAccountClaims(claimIDs: [], resourceIDs: []))
    await waitFor { !second.state.isReading }
    let secondRecord = second.state.record

    // The first account's answer arrives late, with long-post claims: nobody takes it.
    await reader.answer(
      0, claims: ComposeAccountClaims(claimIDs: ["premium-plus"], resourceIDs: []))
    for _ in 0..<50 { await Task.yield() }
    #expect(first.state == .neverRead && first.isInvalidated && !first.isAvailable)
    #expect(second.state.record == secondRecord)
    #expect(second.state.record?.capabilities.allowsLongPosts == false)
  }

  @Test func anAnswerForAnotherAccountOrAnOlderReadIsDropped() async {
    let limits = ComposeCapabilitiesModel(
      source: WrongOwnerReader(answerFor: other), owner: owner, sleep: { _ in })
    limits.open()
    await waitFor { !limits.state.isReading }
    #expect(limits.state == .failed(.unavailable, previous: nil))
  }

  @Test func withoutAReaderOrOwnerNothingIsOffered() {
    let none = ComposeCapabilitiesModel(source: nil, owner: owner)
    none.open()
    #expect(!none.isAvailable && none.state == .neverRead)
    let ownerless = ComposeCapabilitiesModel(source: ScriptedLimitsReader(), owner: nil)
    ownerless.refresh()
    #expect(!ownerless.isAvailable && ownerless.state == .neverRead)
  }

  @Test func limitDurationsAndSizesFormatNaturallyInEnglishAndSimplifiedChinese() throws {
    let catalog = try CompiledCatalogBundle()
    let en = Locale(identifier: "en")
    let zh = Locale(identifier: "zh-Hans")
    let nbsp = "\u{00A0}"

    let cases: [(seconds: Int64, en: String, zh: String)] = [
      (140, "2\(nbsp)min 20\(nbsp)sec", "2\(nbsp)分 20\(nbsp)秒"),
      (1_200, "20\(nbsp)min", "20\(nbsp)分钟"),
      (600, "10\(nbsp)min", "10\(nbsp)分钟"),
      (3_900, "1\(nbsp)hr 5\(nbsp)min", "1\(nbsp)小时 5\(nbsp)分"),
      (59, "59\(nbsp)sec", "59\(nbsp)秒"),
      (0, "0\(nbsp)sec", "0\(nbsp)秒"),
      (3_600, "1\(nbsp)hr", "1\(nbsp)小时"),
      (3_605, "1\(nbsp)hr 5\(nbsp)sec", "1\(nbsp)小时 5\(nbsp)秒"),
      (3_661, "1\(nbsp)hr 1\(nbsp)min 1\(nbsp)sec", "1\(nbsp)小时 1\(nbsp)分 1\(nbsp)秒"),
      (14_400, "4\(nbsp)hr", "4\(nbsp)小时"),
    ]
    for item in cases {
      let enValue = String(
        localized: ComposeLimitFormat.duration(
          .seconds(item.seconds), locale: en, bundle: catalog.description))
      let zhValue = String(
        localized: ComposeLimitFormat.duration(
          .seconds(item.seconds), locale: zh, bundle: catalog.description))
      #expect(enValue == item.en, "en for \(item.seconds)s")
      #expect(zhValue == item.zh, "zh-Hans for \(item.seconds)s")
    }

    // Character counts and decimal video sizes keep a space between number and unit in both locales.
    for (count, expectedEn, expectedZh) in [
      (1, "1\(nbsp)character", "1\(nbsp)个字符"),
      (280, "280\(nbsp)characters", "280\(nbsp)个字符"),
    ] {
      #expect(
        String(
          localized: LocalizedStringResource(
            "\(count) characters", locale: en, bundle: catalog.description)) == expectedEn)
      #expect(
        String(
          localized: LocalizedStringResource(
            "\(count) characters", locale: zh, bundle: catalog.description)) == expectedZh)
    }
    for (bytes, expected) in [
      (Int64(512_000_000), "512 MB"),
      (Int64(512) << 20, "536.9 MB"),
      (Int64(1_024) << 20, "1.07 GB"),
    ] {
      #expect(ComposeLimitFormat.byteCount(bytes, locale: en) == expected)
      #expect(ComposeLimitFormat.byteCount(bytes, locale: zh) == expected)
    }
  }

  @Test func remainingCountAccessibilitySeparatesInteractiveButtonFromReadOnlyText() throws {
    let catalog = try CompiledCatalogBundle()
    let en = Locale(identifier: "en")
    let zh = Locale(identifier: "zh-Hans")
    let nbsp = "\u{00A0}"

    func text(_ resource: LocalizedStringResource?) -> String? {
      resource.map { String(localized: $0) }
    }

    // Interactive button: names the destination ("Account limits"), carries count in value, and
    // provides the hint.
    let enInteractive = ComposerRemainingCountAccessibility.resolve(
      remaining: 280, opensLimits: true, locale: en, bundle: catalog.description)
    #expect(enInteractive.isInteractive)
    #expect(text(enInteractive.label) == "Account limits")
    #expect(text(enInteractive.value) == "280\(nbsp)characters left")
    #expect(text(enInteractive.hint) == "Shows account limits.")

    let zhInteractive = ComposerRemainingCountAccessibility.resolve(
      remaining: 280, opensLimits: true, locale: zh, bundle: catalog.description)
    #expect(zhInteractive.isInteractive)
    #expect(text(zhInteractive.label) == "账号权益")
    #expect(text(zhInteractive.value) == "剩余 280\(nbsp)个字符")
    #expect(text(zhInteractive.hint) == "显示账号权益。")

    // Singular, zero, negative (over limit), and async counting states.
    let enOneLeft = ComposerRemainingCountAccessibility.resolve(
      remaining: 1, opensLimits: true, locale: en, bundle: catalog.description)
    #expect(text(enOneLeft.value) == "1\(nbsp)character left")
    let enZeroLeft = ComposerRemainingCountAccessibility.resolve(
      remaining: 0, opensLimits: true, locale: en, bundle: catalog.description)
    #expect(text(enZeroLeft.value) == "0\(nbsp)characters left")
    let enOneOver = ComposerRemainingCountAccessibility.resolve(
      remaining: -1, opensLimits: true, locale: en, bundle: catalog.description)
    #expect(text(enOneOver.value) == "1\(nbsp)character over")
    let zhOver = ComposerRemainingCountAccessibility.resolve(
      remaining: -12, opensLimits: true, locale: zh, bundle: catalog.description)
    #expect(text(zhOver.label) == "账号权益")
    #expect(text(zhOver.value) == "超出 12\(nbsp)个字符")
    #expect(text(zhOver.hint) == "显示账号权益。")
    let zhCounting = ComposerRemainingCountAccessibility.resolve(
      remaining: nil, opensLimits: true, locale: zh, bundle: catalog.description)
    #expect(text(zhCounting.value) == "正在统计字数")

    // Read-only state (mismatched account or unavailable): count is the label, no value or hint.
    let zhReadOnly = ComposerRemainingCountAccessibility.resolve(
      remaining: 280, opensLimits: false, locale: zh, bundle: catalog.description)
    #expect(!zhReadOnly.isInteractive)
    #expect(text(zhReadOnly.label) == "剩余 280\(nbsp)个字符")
    #expect(zhReadOnly.value == nil)
    #expect(zhReadOnly.hint == nil)

    let enReadOnlyOver = ComposerRemainingCountAccessibility.resolve(
      remaining: -5, opensLimits: false, locale: en, bundle: catalog.description)
    #expect(!enReadOnlyOver.isInteractive)
    #expect(text(enReadOnlyOver.label) == "5\(nbsp)characters over")
    #expect(enReadOnlyOver.value == nil)
    #expect(enReadOnlyOver.hint == nil)

    // Interactivity gating matches account owner and availability.
    let matching = ComposeCapabilitiesModel(source: ScriptedLimitsReader(), owner: owner)
    let foreign = ComposeCapabilitiesModel(source: ScriptedLimitsReader(), owner: other)
    let unavailable = ComposeCapabilitiesModel(source: nil, owner: owner)
    #expect(ComposerRemainingCountAccessibility.opensLimits(owner: owner, capabilities: matching))
    #expect(!ComposerRemainingCountAccessibility.opensLimits(owner: owner, capabilities: foreign))
    #expect(
      !ComposerRemainingCountAccessibility.opensLimits(owner: owner, capabilities: unavailable))
    #expect(!ComposerRemainingCountAccessibility.opensLimits(owner: owner, capabilities: nil))
    matching.invalidate()
    #expect(!ComposerRemainingCountAccessibility.opensLimits(owner: owner, capabilities: matching))
  }
}

/// Compiles `Roost/Localizable.xcstrings` into a temporary `.bundle` so host tests exercise real
/// `LocalizedStringResource` lookups for both `en` and `zh-Hans`, including plural variations.
private final class CompiledCatalogBundle {
  let url: URL
  var description: LocalizedStringResource.BundleDescription { .atURL(url) }

  init() throws {
    let repoRoot = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    let catalogURL = repoRoot.appendingPathComponent("Roost/Localizable.xcstrings")
    let raw = try Data(contentsOf: catalogURL)
    let json = try JSONSerialization.jsonObject(with: raw) as? [String: Any]
    let strings = json?["strings"] as? [String: Any] ?? [:]

    url = FileManager.default.temporaryDirectory
      .appendingPathComponent("roost-catalog-\(UUID().uuidString).bundle")
    for language in ["en", "zh-Hans"] {
      var plain: [String: String] = [:]
      var plurals: [String: Any] = [:]
      for (key, entryAny) in strings {
        guard let entry = entryAny as? [String: Any],
          let localizations = entry["localizations"] as? [String: Any],
          let lang = localizations[language] as? [String: Any]
        else { continue }
        if let unit = lang["stringUnit"] as? [String: Any],
          let value = unit["value"] as? String
        {
          plain[key] = value
        } else if let variations = lang["variations"] as? [String: Any],
          let plural = variations["plural"] as? [String: Any]
        {
          var rule: [String: String] = [
            "NSStringFormatSpecTypeKey": "NSStringPluralRuleType",
            "NSStringFormatValueTypeKey": "lld",
          ]
          for (form, formAny) in plural {
            if let formDict = formAny as? [String: Any],
              let unit = formDict["stringUnit"] as? [String: Any],
              let value = unit["value"] as? String
            {
              rule[form] = value
            }
          }
          plurals[key] = [
            "NSStringLocalizedFormatKey": "%#@arg1@",
            "arg1": rule,
          ]
        }
      }
      let lproj = url.appendingPathComponent("\(language).lproj")
      try FileManager.default.createDirectory(at: lproj, withIntermediateDirectories: true)
      try PropertyListSerialization.data(fromPropertyList: plain, format: .binary, options: 0)
        .write(to: lproj.appendingPathComponent("Localizable.strings"))
      if !plurals.isEmpty {
        try PropertyListSerialization.data(fromPropertyList: plurals, format: .xml, options: 0)
          .write(to: lproj.appendingPathComponent("Localizable.stringsdict"))
      }
    }
  }

  deinit { try? FileManager.default.removeItem(at: url) }
}
