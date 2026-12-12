import Foundation
import Observation
import RoostDomain
import RoostIdentity
import RoostText
import Synchronization
import Testing

@testable import RoostUI

@Suite(.timeLimit(.minutes(1))) @MainActor struct UnsentEditorMetricsTests {
  private final class Counter {
    var total = 0
    var byText: [String: Int] = [:]

    func measure(_ text: String) -> Int {
      total += 1
      byText[text, default: 0] += 1
      return PostLength.remaining(text)
    }
  }

  private nonisolated final class Redraws: Sendable {
    let count = Mutex(0)
  }

  private nonisolated final class AsyncProbe: Sendable {
    struct State: Sendable {
      var total = 0
      var inFlight = 0
      var maxInFlight = 0
      var ranOnMain: [Bool] = []
      var byText: [String: Int] = [:]
    }

    let state = Mutex(State())

    func recordStart(text: String, onMain: Bool) {
      state.withLock { state in
        state.total += 1
        state.inFlight += 1
        state.maxInFlight = max(state.maxInFlight, state.inFlight)
        state.ranOnMain.append(onMain)
        state.byText[text, default: 0] += 1
      }
    }

    func recordFinish() {
      state.withLock { $0.inFlight -= 1 }
    }
  }

  private actor MeasurementGate {
    private var entries: [String] = []
    private var entryWaiters: [CheckedContinuation<String, Never>] = []
    private var releaseWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var autoReleased: Set<String> = []

    func pause(for text: String) async {
      if !entryWaiters.isEmpty {
        entryWaiters.removeFirst().resume(returning: text)
      } else {
        entries.append(text)
      }
      if autoReleased.remove(text) != nil { return }
      await withCheckedContinuation { continuation in
        releaseWaiters[text, default: []].append(continuation)
      }
    }

    func waitForEntry() async -> String {
      if !entries.isEmpty {
        return entries.removeFirst()
      }
      return await withCheckedContinuation { continuation in
        entryWaiters.append(continuation)
      }
    }

    func release(_ text: String) {
      if var waiters = releaseWaiters.removeValue(forKey: text), !waiters.isEmpty {
        let first = waiters.removeFirst()
        if !waiters.isEmpty { releaseWaiters[text] = waiters }
        first.resume()
      } else {
        autoReleased.insert(text)
      }
    }
  }

  private nonisolated static func currentThreadIsMain() -> Bool {
    Thread.isMainThread
  }

  private func trackInvalidations(_ read: () -> Void) -> Redraws {
    let redraws = Redraws()
    withObservationTracking(read) {
      redraws.count.withLock { $0 += 1 }
    }
    return redraws
  }

  private func threadContent(root: String, parts: [String]) -> UnsentContent {
    UnsentContent.text(root, thread: parts)
  }

  private func setThreadPart(_ content: inout UnsentContent, at index: Int, text: String) {
    var values = content.fields["thread_tweets"]?.arrayValue ?? []
    var fields = values[index].objectValue ?? [:]
    fields["status"] = .string(text)
    values[index] = .object(fields)
    content.fields["thread_tweets"] = .array(values)
  }

  @Test func sharesPerPartCountsAcrossEligibilityRootAndRowsAndSkipsRepeatedRenders() {
    let counter = Counter()
    let metrics = UnsentEditorMetrics(measureRemaining: counter.measure)
    let parts = (0..<24).map { index in
      "Part \(index) 中文测试 🚀 https://example.com/p/\(index)"
    }
    var content = threadContent(root: "Root post 中文 https://example.com/root", parts: parts)
    let partIDs = parts.map { _ in UUID() }

    // First full render: eligibility + root counter + 4 visible thread rows measure each part once.
    let firstEligibility = metrics.eligibility(for: content, scheduled: false, partIDs: partIDs)
    #expect(firstEligibility == UnsentEligibility.content(content, scheduled: false))
    #expect(firstEligibility == .supported)
    #expect(
      metrics.rootRemaining(for: content.text ?? "") == PostLength.remaining(content.text ?? ""))
    for index in 0..<4 {
      #expect(
        metrics.threadPartRemaining(id: partIDs[index], text: parts[index], partIDs: partIDs)
          == PostLength.remaining(parts[index]))
    }
    #expect(counter.total == 25)
    #expect(metrics.hasCachedRoot && metrics.cachedThreadPartCount == 24)

    // Repeated renders (e.g. layout/timer ticks) do zero recomputation.
    for _ in 0..<3 {
      #expect(metrics.eligibility(for: content, scheduled: false, partIDs: partIDs) == .supported)
      _ = metrics.rootRemaining(for: content.text ?? "")
      for index in 0..<4 {
        _ = metrics.threadPartRemaining(id: partIDs[index], text: parts[index], partIDs: partIDs)
      }
    }
    #expect(counter.total == 25)

    // Editing root recounts only root.
    let updatedRoot = "Root post edited 中文 https://example.com/root"
    content.fields["status"] = .string(updatedRoot)
    #expect(metrics.eligibility(for: content, scheduled: false, partIDs: partIDs) == .supported)
    #expect(metrics.rootRemaining(for: updatedRoot) == PostLength.remaining(updatedRoot))
    for index in 0..<4 {
      _ = metrics.threadPartRemaining(id: partIDs[index], text: parts[index], partIDs: partIDs)
    }
    #expect(counter.total == 26)
    #expect(counter.byText[updatedRoot] == 1)

    // Editing one thread part recounts only that part.
    let updatedPart2 = "Part 2 updated ✨"
    setThreadPart(&content, at: 2, text: updatedPart2)
    #expect(metrics.eligibility(for: content, scheduled: false, partIDs: partIDs) == .supported)
    #expect(metrics.rootRemaining(for: updatedRoot) == PostLength.remaining(updatedRoot))
    for index in 0..<4 {
      let text = index == 2 ? updatedPart2 : parts[index]
      #expect(
        metrics.threadPartRemaining(id: partIDs[index], text: text, partIDs: partIDs)
          == PostLength.remaining(text))
    }
    #expect(counter.total == 27)
    #expect(counter.byText[updatedPart2] == 1)
  }

  @Test func coversEmptyPartsPermissionsMediaAndSchedulingWithShortCircuit() {
    let counter = Counter()
    let metrics = UnsentEditorMetrics(measureRemaining: counter.measure)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let validDate = now.addingTimeInterval(3600)
    let validThread = threadContent(root: "Root", parts: ["P1", "P2"])
    let partIDs = [UUID(), UUID()]

    // Permissions / unchanged gates short-circuit without measuring any text.
    #expect(
      metrics.isSaveDisabled(
        editable: false, hasRemoteChanges: true, content: validThread, scheduled: false,
        date: validDate, now: now, partIDs: partIDs))
    #expect(
      metrics.isSaveDisabled(
        editable: true, hasRemoteChanges: false, content: validThread, scheduled: false,
        date: validDate, now: now, partIDs: partIDs))
    #expect(counter.total == 0)

    // Empty root without media is incomplete without measuring.
    let emptyRoot = UnsentContent.text("   \n")
    #expect(metrics.eligibility(for: emptyRoot, scheduled: false, partIDs: []) == .incomplete)
    #expect(UnsentEligibility.content(emptyRoot, scheduled: false) == .incomplete)
    #expect(counter.total == 0)

    // Whitespace root with media is supported.
    var mediaRoot = UnsentContent.text("   ")
    mediaRoot.fields["media_ids"] = .array([.string("12345")])
    #expect(metrics.eligibility(for: mediaRoot, scheduled: false, partIDs: []) == .supported)
    #expect(UnsentEligibility.content(mediaRoot, scheduled: false) == .supported)

    // Empty thread part without media fails; empty thread part with media succeeds.
    var emptyPartThread = threadContent(root: "Root", parts: [""])
    let singleID = [UUID()]
    #expect(
      metrics.eligibility(for: emptyPartThread, scheduled: false, partIDs: singleID) == .incomplete)
    #expect(UnsentEligibility.content(emptyPartThread, scheduled: false) == .incomplete)

    emptyPartThread.fields["thread_tweets"] = .array([
      .object(["status": .string(""), "media_ids": .array([.string("999")])])
    ])
    #expect(
      metrics.eligibility(for: emptyPartThread, scheduled: false, partIDs: singleID) == .supported)
    #expect(UnsentEligibility.content(emptyPartThread, scheduled: false) == .supported)

    // Scheduling time boundaries and reply/quote restrictions match original rules.
    let pastDate = now.addingTimeInterval(-60)
    let tooFarDate = now.addingTimeInterval(60 * 60 * 24 * 365 * 2)
    #expect(
      !metrics.isSaveDisabled(
        editable: true, hasRemoteChanges: true, content: validThread, scheduled: true,
        date: validDate, now: now, partIDs: partIDs))
    #expect(
      metrics.isSaveDisabled(
        editable: true, hasRemoteChanges: true, content: validThread, scheduled: true,
        date: pastDate, now: now, partIDs: partIDs))
    #expect(
      metrics.isSaveDisabled(
        editable: true, hasRemoteChanges: true, content: validThread, scheduled: true,
        date: tooFarDate, now: now, partIDs: partIDs))

    let reply = UnsentContent.text("Replying", replyTo: "42")
    let quote = UnsentContent.text("Quoting", quoteURL: "https://x.com/user/status/42")
    #expect(metrics.eligibility(for: reply, scheduled: true, partIDs: []) == .scheduleTarget)
    #expect(UnsentEligibility.content(reply, scheduled: true) == .scheduleTarget)
    #expect(metrics.eligibility(for: reply, scheduled: false, partIDs: []) == .supported)
    #expect(metrics.eligibility(for: quote, scheduled: true, partIDs: []) == .scheduleTarget)
    #expect(UnsentEligibility.content(quote, scheduled: true) == .scheduleTarget)
    #expect(
      metrics.isSaveDisabled(
        editable: true, hasRemoteChanges: true, content: quote, scheduled: true,
        date: validDate, now: now, partIDs: []))
  }

  @Test func overLimitShortCircuitsAndAvoidsRecountingLargePastedPart() {
    let counter = Counter()
    let metrics = UnsentEditorMetrics(measureRemaining: counter.measure)
    let exactLimit = String(repeating: "a", count: 280)
    let overLimit = String(repeating: "a", count: 281)
    let partIDs = (0..<24).map { _ in UUID() }
    let validParts = (0..<24).map { "Part \($0)" }

    // Over-limit root short-circuits before measuring any thread part.
    var content = threadContent(root: overLimit, parts: validParts)
    #expect(metrics.eligibility(for: content, scheduled: false, partIDs: partIDs) == .incomplete)
    #expect(UnsentEligibility.content(content, scheduled: false) == .incomplete)
    #expect(counter.total == 1)

    // Exact 280 root passes.
    content.fields["status"] = .string(exactLimit)
    #expect(metrics.eligibility(for: content, scheduled: false, partIDs: partIDs) == .supported)
    #expect(UnsentEligibility.content(content, scheduled: false) == .supported)

    // Pasting a 24KB over-limit string into part 0 measures it once; later root edits reuse it.
    let hugePart = String(repeating: "漢", count: 8_000)
    setThreadPart(&content, at: 0, text: hugePart)
    let beforeHuge = counter.total
    #expect(metrics.eligibility(for: content, scheduled: false, partIDs: partIDs) == .incomplete)
    #expect(UnsentEligibility.content(content, scheduled: false) == .incomplete)
    #expect(
      metrics.threadPartRemaining(id: partIDs[0], text: hugePart, partIDs: partIDs)
        == PostLength.remaining(hugePart))
    #expect(counter.total - beforeHuge == 1)
    #expect(counter.byText[hugePart] == 1)

    content.fields["status"] = .string("Typing in root while part 0 is huge")
    let beforeKeystroke = counter.total
    #expect(metrics.eligibility(for: content, scheduled: false, partIDs: partIDs) == .incomplete)
    _ = metrics.rootRemaining(for: content.text ?? "")
    _ = metrics.threadPartRemaining(id: partIDs[0], text: hugePart, partIDs: partIDs)
    #expect(counter.total - beforeKeystroke == 1)
    #expect(counter.byText[hugePart] == 1)
  }

  @Test func handlesInsertDeleteReorderDuplicatesAndUnicodeNormalization() {
    let counter = Counter()
    let metrics = UnsentEditorMetrics(measureRemaining: counter.measure)
    var partIDs = [UUID(), UUID(), UUID()]
    var parts = ["Same text", "Unique middle", "Same text"]
    var content = threadContent(root: "Same text", parts: parts)

    #expect(metrics.eligibility(for: content, scheduled: false, partIDs: partIDs) == .supported)
    #expect(counter.total == 4)

    // Insert a part in the middle: only the new part is measured.
    let insertedID = UUID()
    partIDs.insert(insertedID, at: 1)
    parts.insert("Inserted part", at: 1)
    content = threadContent(root: "Same text", parts: parts)
    #expect(metrics.eligibility(for: content, scheduled: false, partIDs: partIDs) == .supported)
    #expect(counter.total == 5)
    #expect(metrics.cachedThreadPartCount == 4)

    // Reorder parts alongside their partIDs: zero recomputations.
    partIDs.reverse()
    parts.reverse()
    content = threadContent(root: "Same text", parts: parts)
    #expect(metrics.eligibility(for: content, scheduled: false, partIDs: partIDs) == .supported)
    #expect(counter.total == 5)

    // Delete a part: zero recomputations and stale entry is evicted immediately.
    partIDs.remove(at: 2)
    parts.remove(at: 2)
    content = threadContent(root: "Same text", parts: parts)
    #expect(metrics.eligibility(for: content, scheduled: false, partIDs: partIDs) == .supported)
    #expect(counter.total == 5)
    #expect(metrics.cachedThreadPartCount == 3)

    // Editing one of two duplicate-text parts recounts only that part.
    parts[0] = "Edited duplicate"
    content = threadContent(root: "Same text", parts: parts)
    #expect(metrics.eligibility(for: content, scheduled: false, partIDs: partIDs) == .supported)
    #expect(counter.total == 6)

    // Positional reorder without matching partIDs still returns exact values.
    let swapped = Array(parts.reversed())
    content = threadContent(root: "Same text", parts: swapped)
    #expect(
      metrics.eligibility(for: content, scheduled: false, partIDs: partIDs)
        == UnsentEligibility.content(content, scheduled: false))
    for index in swapped.indices {
      #expect(
        metrics.threadPartRemaining(id: partIDs[index], text: swapped[index], partIDs: partIDs)
          == PostLength.remaining(swapped[index]))
    }

    // Unicode NFC/NFD equivalence and non-canonical distinct characters match PostLength.
    let nfc = "caf\u{00E9} \u{304C}"
    let nfd = "cafe\u{0301} \u{304B}\u{3099}"
    #expect(metrics.rootRemaining(for: nfc) == PostLength.remaining(nfc))
    #expect(metrics.rootRemaining(for: nfd) == PostLength.remaining(nfd))
    #expect(metrics.rootRemaining(for: "A") == PostLength.remaining("A"))
    #expect(metrics.rootRemaining(for: "\u{FF21}") == PostLength.remaining("\u{FF21}"))
    #expect(metrics.rootRemaining(for: "#") == PostLength.remaining("#"))
    let keycapHash = "#\u{FE0F}\u{20E3}"
    #expect(metrics.rootRemaining(for: keycapHash) == PostLength.remaining(keycapHash))
  }

  @Test func handlesInvalidContentSafeDegradationBoundAndLifecycleRelease() {
    let counter = Counter()
    let metrics = UnsentEditorMetrics(measureRemaining: counter.measure)

    // Missing / malformed / non-restorable content returns incomplete safely without measuring.
    let emptyFields = UnsentContent(fields: [:])
    #expect(metrics.eligibility(for: emptyFields, scheduled: false, partIDs: []) == .incomplete)
    #expect(UnsentEligibility.content(emptyFields, scheduled: false) == .incomplete)

    var unresolved = UnsentContent.text("Hello")
    unresolved.unresolvedFields = ["unknown_field"]
    #expect(metrics.eligibility(for: unresolved, scheduled: false, partIDs: []) == .incomplete)
    #expect(UnsentEligibility.content(unresolved, scheduled: false) == .incomplete)

    var missingPartStatus = UnsentContent.text("Hello")
    missingPartStatus.fields["thread_tweets"] = .array([.object(["media_ids": .array([])])])
    #expect(
      metrics.eligibility(for: missingPartStatus, scheduled: false, partIDs: [UUID()])
        == .incomplete)
    #expect(UnsentEligibility.content(missingPartStatus, scheduled: false) == .incomplete)
    #expect(counter.total == 0)

    // Fewer partIDs than parts degrades safely to direct measurement without crashing.
    let content = threadContent(root: "Root", parts: ["One", "Two", "Three"])
    #expect(
      metrics.eligibility(for: content, scheduled: false, partIDs: [UUID()])
        == UnsentEligibility.content(content, scheduled: false))
    #expect(metrics.cachedThreadPartCount == 1)

    // Cache never exceeds 24 thread parts even when given > 24 partIDs or untracked IDs.
    let oversizedIDs = (0..<28).map { _ in UUID() }
    for (index, id) in oversizedIDs.enumerated() {
      let text = "Overflow \(index)"
      #expect(
        metrics.threadPartRemaining(id: id, text: text, partIDs: oversizedIDs)
          == PostLength.remaining(text))
    }
    #expect(metrics.cachedThreadPartCount == UnsentEditorMetrics.maximumThreadPartCount)
    #expect(
      metrics.threadPartRemaining(id: UUID(), text: "Untracked", partIDs: oversizedIDs)
        == PostLength.remaining("Untracked"))
    #expect(metrics.cachedThreadPartCount == UnsentEditorMetrics.maximumThreadPartCount)

    // Per-editor instances do not share state, and releasing the view box frees the cache.
    let secondCounter = Counter()
    let secondMetrics = UnsentEditorMetrics(measureRemaining: secondCounter.measure)
    _ = secondMetrics.rootRemaining(for: "Root")
    #expect(secondCounter.total == 1)

    var box: LazyStateBox<UnsentEditorMetrics>? = LazyStateBox()
    weak var weakMetrics: UnsentEditorMetrics?
    if let instance = box?.value {
      weakMetrics = instance
      _ = instance.rootRemaining(for: "account-a draft")
      #expect(instance.hasCachedRoot)
    }
    #expect(weakMetrics != nil)
    box = nil
    #expect(weakMetrics == nil)
  }

  @Test func asyncPathHonorsThresholdRunsOffMainScopesObservationAndPreservesEligibility()
    async throws
  {
    let syncCounter = Counter()
    let probe = AsyncProbe()
    let metrics = UnsentEditorMetrics(
      measureRemaining: syncCounter.measure,
      measureRemainingOffMain: { text in
        probe.recordStart(text: text, onMain: Self.currentThreadIsMain())
        defer { probe.recordFinish() }
        return PostLength.remaining(text)
      })
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let validDate = now.addingTimeInterval(3600)

    // Exact 4096 UTF-8 bytes remains synchronous with zero async tasks and zero observation churn.
    let atThreshold = String(repeating: "a", count: UnsentEditorMetrics.asynchronousUTF8Threshold)
    #expect(!UnsentEditorMetrics.requiresAsynchronousMeasurement(atThreshold))
    let atThresholdContent = UnsentContent.text(atThreshold)
    #expect(metrics.asynchronousMeasurementTaskID(for: atThresholdContent, partIDs: []) == nil)
    let shortRedraws = trackInvalidations {
      #expect(metrics.displayRootRemaining(for: atThreshold) == PostLength.remaining(atThreshold))
      #expect(
        metrics.displayEligibility(for: atThresholdContent, scheduled: false, partIDs: [])
          == .incomplete)
    }
    #expect(syncCounter.total == 1)
    #expect(probe.state.withLock { $0.total } == 0)
    #expect(shortRedraws.count.withLock { $0 } == 0)

    // 4097 UTF-8 bytes valid URL (> 4096 bytes yet <= 280 weighted chars) never runs sync PostLength
    // in display calls, disables save/publish while pending, resolves off-main, then enables both.
    let longURL =
      String(repeating: "👨🏻‍👩🏽‍👧🏽‍👦🏻", count: 99) + " https://example.com/"
      + String(repeating: "a", count: 17)
    #expect(longURL.utf8.count == UnsentEditorMetrics.asynchronousUTF8Threshold + 1)
    #expect(UnsentEditorMetrics.requiresAsynchronousMeasurement(longURL))
    let longURLContent = UnsentContent.text(longURL)
    let syncBeforeLong = syncCounter.total
    let taskID = try #require(
      metrics.asynchronousMeasurementTaskID(for: longURLContent, partIDs: []))
    #expect(taskID.segments == [.init(target: .root, text: longURL)])

    let observerRedraws = trackInvalidations {
      _ = metrics.asynchronousMeasurementTaskID(for: longURLContent, partIDs: [])
    }
    let rootRedraws = trackInvalidations {
      #expect(metrics.displayRootRemaining(for: longURL) == nil)
    }
    let actionRedraws = trackInvalidations {
      #expect(metrics.displayEligibility(for: longURLContent, scheduled: false, partIDs: []) == nil)
      #expect(
        metrics.isDisplaySaveDisabled(
          editable: true, hasRemoteChanges: true, content: longURLContent, scheduled: false,
          date: validDate, now: now, partIDs: []))
      #expect(
        metrics.isDisplayPublishDisabled(
          canPublish: true, content: longURLContent, partIDs: []))
    }
    let unrelatedPartID = UUID()
    let unrelatedLongPart = String(repeating: "漢", count: 1500)
    let threadRedraws = trackInvalidations {
      #expect(
        metrics.displayThreadPartRemaining(
          id: unrelatedPartID, text: unrelatedLongPart, partIDs: [unrelatedPartID]) == nil)
    }
    // Zero synchronous PostLength calls occurred on any > 4096 UTF-8 byte segment.
    #expect(syncCounter.total == syncBeforeLong)

    await metrics.measure(taskID, partIDs: [])

    let probeSnapshot = probe.state.withLock { $0 }
    #expect(probeSnapshot.total == 1)
    #expect(probeSnapshot.ranOnMain == [false])
    #expect(observerRedraws.count.withLock { $0 } == 0)
    #expect(rootRedraws.count.withLock { $0 } == 1)
    #expect(actionRedraws.count.withLock { $0 } == 1)
    #expect(threadRedraws.count.withLock { $0 } == 0)
    #expect(metrics.displayRootRemaining(for: longURL) == PostLength.remaining(longURL))
    #expect(
      metrics.displayEligibility(for: longURLContent, scheduled: false, partIDs: []) == .supported)
    #expect(
      !metrics.isDisplaySaveDisabled(
        editable: true, hasRemoteChanges: true, content: longURLContent, scheduled: false,
        date: validDate, now: now, partIDs: []))
    #expect(
      !metrics.isDisplayPublishDisabled(
        canPublish: true, content: longURLContent, partIDs: []))

    // Re-running measure on the already-cached taskID skips measurement and emits no redraws.
    let cachedRedraws = trackInvalidations {
      _ = metrics.displayRootRemaining(for: longURL)
    }
    await metrics.measure(taskID, partIDs: [])
    #expect(probe.state.withLock { $0.total } == 1)
    #expect(cachedRedraws.count.withLock { $0 } == 0)

    // 24720 UTF-8 byte mixed emoji/CJK/link paste resolves off-main as over-limit; typing a short
    // thread part keeps the taskID identical and never re-measures the pasted root.
    let mixedUnit = "普通中文测试 🐦🇨🇳👨‍👩‍👧‍👦ß プロジェクト https://example.org/a/1/ "
    let pasted = String(repeating: mixedUnit, count: 240)
    #expect(pasted.utf8.count > 20_000)
    let partID = UUID()
    var thread = threadContent(root: pasted, parts: ["Short part"])
    let pastedTaskID = try #require(
      metrics.asynchronousMeasurementTaskID(for: thread, partIDs: [partID]))
    #expect(metrics.displayRootRemaining(for: pasted) == nil)
    #expect(syncCounter.total == syncBeforeLong)
    await metrics.measure(pastedTaskID, partIDs: [partID])
    #expect(metrics.displayRootRemaining(for: pasted) == PostLength.remaining(pasted))
    #expect(
      metrics.displayEligibility(for: thread, scheduled: false, partIDs: [partID]) == .incomplete)
    #expect(
      metrics.isDisplaySaveDisabled(
        editable: true, hasRemoteChanges: true, content: thread, scheduled: false,
        date: validDate, now: now, partIDs: [partID]))
    #expect(
      metrics.isDisplayPublishDisabled(
        canPublish: true, content: thread, partIDs: [partID]))

    setThreadPart(&thread, at: 0, text: "Short part edited")
    let afterShortEditTaskID = metrics.asynchronousMeasurementTaskID(for: thread, partIDs: [partID])
    #expect(afterShortEditTaskID == pastedTaskID)
    #expect(
      metrics.displayThreadPartRemaining(id: partID, text: "Short part edited", partIDs: [partID])
        == PostLength.remaining("Short part edited"))
    #expect(probe.state.withLock { $0.total } == 2)
  }

  @Test func asyncThreadMeasuresSequentiallyReusesCacheOnEditReorderDeleteAndGuardsOverflow()
    async throws
  {
    let syncCounter = Counter()
    let probe = AsyncProbe()
    let metrics = UnsentEditorMetrics(
      measureRemaining: syncCounter.measure,
      measureRemainingOffMain: { text in
        probe.recordStart(text: text, onMain: Self.currentThreadIsMain())
        await Task.yield()
        defer { probe.recordFinish() }
        return PostLength.remaining(text)
      })

    let root = String(repeating: "👨🏻‍👩🏽‍👧🏽‍👦🏻", count: 105) + " https://example.com/root/"
    let partIDs = (0..<24).map { _ in UUID() }
    var parts = (0..<24).map { index in
      String(repeating: "👨🏻‍👩🏽‍👧🏽‍👦🏻", count: 105) + " https://example.com/p/\(index)/"
    }
    var content = threadContent(root: root, parts: parts)

    let taskID = try #require(metrics.asynchronousMeasurementTaskID(for: content, partIDs: partIDs))
    #expect(taskID.segments.count == 25)
    #expect(metrics.displayEligibility(for: content, scheduled: false, partIDs: partIDs) == nil)
    #expect(syncCounter.total == 0)

    // All 25 long segments measure sequentially (never 25 concurrent tasks), all off-main.
    await metrics.measure(taskID, partIDs: partIDs)
    let initialSnapshot = probe.state.withLock { $0 }
    #expect(initialSnapshot.total == 25)
    #expect(initialSnapshot.maxInFlight == 1)
    #expect(initialSnapshot.ranOnMain.allSatisfy { !$0 })
    #expect(metrics.hasCachedRoot && metrics.cachedThreadPartCount == 24)
    #expect(
      metrics.displayEligibility(for: content, scheduled: false, partIDs: partIDs) == .supported)
    #expect(syncCounter.total == 0)

    // Editing only part 2 measures only part 2 off-main and reuses all other 24 cached entries.
    let editedPart2 = String(repeating: "👨🏻‍👩🏽‍👧🏽‍👦🏻", count: 105) + " https://example.com/p/2/edited/"
    parts[2] = editedPart2
    setThreadPart(&content, at: 2, text: editedPart2)
    #expect(
      metrics.displayThreadPartRemaining(id: partIDs[2], text: editedPart2, partIDs: partIDs) == nil
    )
    let editTaskID = try #require(
      metrics.asynchronousMeasurementTaskID(for: content, partIDs: partIDs))
    await metrics.measure(editTaskID, partIDs: partIDs)
    #expect(probe.state.withLock { $0.total } == 26)
    #expect(
      metrics.displayThreadPartRemaining(id: partIDs[2], text: editedPart2, partIDs: partIDs)
        == PostLength.remaining(editedPart2))

    // Reordering parts with their partIDs reuses cache with zero sync or async measurements.
    let reorderedIDs = Array(partIDs.reversed())
    let reorderedParts = Array(parts.reversed())
    let reorderedContent = threadContent(root: root, parts: reorderedParts)
    #expect(
      metrics.displayEligibility(
        for: reorderedContent, scheduled: false, partIDs: reorderedIDs) == .supported)
    let reorderedTaskID = try #require(
      metrics.asynchronousMeasurementTaskID(for: reorderedContent, partIDs: reorderedIDs))
    await metrics.measure(reorderedTaskID, partIDs: reorderedIDs)
    #expect(probe.state.withLock { $0.total } == 26)
    #expect(syncCounter.total == 0)

    // Deleting a long part evicts its cached entry immediately.
    var trimmedIDs = reorderedIDs
    var trimmedParts = reorderedParts
    trimmedIDs.remove(at: 0)
    trimmedParts.remove(at: 0)
    let trimmedContent = threadContent(root: root, parts: trimmedParts)
    #expect(
      metrics.displayEligibility(for: trimmedContent, scheduled: false, partIDs: trimmedIDs)
        == .supported)
    #expect(metrics.cachedThreadPartCount == 23)

    // Untracked overflow long part never triggers sync PostLength and stays disabled (nil).
    let overflowContent = threadContent(
      root: "Short root",
      parts: ["Short 0", String(repeating: "漢", count: 1500)])
    #expect(
      metrics.displayEligibility(for: overflowContent, scheduled: false, partIDs: [UUID()]) == nil)
    #expect(syncCounter.byText[String(repeating: "漢", count: 1500)] == nil)
    #expect(metrics.cachedThreadPartCount <= UnsentEditorMetrics.maximumThreadPartCount)
  }

  @Test func asyncPathCancelsAndDropsStaleResultsAcrossRapidEditsUndoDeleteAndSessionReset()
    async throws
  {
    let syncCounter = Counter()
    let gate = MeasurementGate()
    let metrics = UnsentEditorMetrics(
      measureRemaining: syncCounter.measure,
      measureRemainingOffMain: { text in
        await gate.pause(for: text)
        return PostLength.remaining(text)
      })

    // 1. Rapid edit: stale task T1 is cancelled and replaced by T2; T1 never writes to cache.
    let text1 = String(repeating: "👨🏻‍👩🏽‍👧🏽‍👦🏻", count: 105) + " https://example.com/v1/"
    let text2 = String(repeating: "👨🏻‍👩🏽‍👧🏽‍👦🏻", count: 105) + " https://example.com/v2/"
    let taskID1 = try #require(
      metrics.asynchronousMeasurementTaskID(for: UnsentContent.text(text1), partIDs: []))
    let taskID2 = try #require(
      metrics.asynchronousMeasurementTaskID(for: UnsentContent.text(text2), partIDs: []))

    let running1 = Task { await metrics.measure(taskID1, partIDs: []) }
    #expect(await gate.waitForEntry() == text1)
    running1.cancel()
    let running2 = Task { await metrics.measure(taskID2, partIDs: []) }
    #expect(await gate.waitForEntry() == text2)
    await gate.release(text1)
    await running1.value
    #expect(metrics.displayRootRemaining(for: text1) == nil)
    await gate.release(text2)
    await running2.value
    #expect(metrics.displayRootRemaining(for: text2) == PostLength.remaining(text2))

    // 2. Undo to short text while long text is in flight: stale long result cannot overwrite short.
    let text3 = String(repeating: "👨🏻‍👩🏽‍👧🏽‍👦🏻", count: 105) + " https://example.com/v3/"
    let taskID3 = try #require(
      metrics.asynchronousMeasurementTaskID(for: UnsentContent.text(text3), partIDs: []))
    let running3 = Task { await metrics.measure(taskID3, partIDs: []) }
    #expect(await gate.waitForEntry() == text3)
    #expect(metrics.displayRootRemaining(for: "ok") == PostLength.remaining("ok"))
    let syncAfterShort = syncCounter.total
    await gate.release(text3)
    await running3.value
    #expect(metrics.displayRootRemaining(for: "ok") == PostLength.remaining("ok"))
    #expect(syncCounter.total == syncAfterShort)
    #expect(metrics.displayRootRemaining(for: text3) == nil)

    // 3. Deleting a long thread part mid-flight drops its result and keeps cache empty.
    let partID = UUID()
    let longPart = String(repeating: "👨🏻‍👩🏽‍👧🏽‍👦🏻", count: 105) + " https://example.com/part/"
    let thread = threadContent(root: "Short", parts: [longPart])
    let partTaskID = try #require(
      metrics.asynchronousMeasurementTaskID(for: thread, partIDs: [partID]))
    let runningPart = Task { await metrics.measure(partTaskID, partIDs: [partID]) }
    #expect(await gate.waitForEntry() == longPart)
    metrics.syncThreadPartIDs([])
    runningPart.cancel()
    await gate.release(longPart)
    await runningPart.value
    #expect(metrics.cachedThreadPartCount == 0)

    // 4. Session/account reset mid-flight invalidates stale results and rotates sessionID.
    let text4 = String(repeating: "👨🏻‍👩🏽‍👧🏽‍👦🏻", count: 105) + " https://example.com/v4/"
    let content4 = UnsentContent.text(text4)
    let taskID4 = try #require(metrics.asynchronousMeasurementTaskID(for: content4, partIDs: []))
    let running4 = Task { await metrics.measure(taskID4, partIDs: []) }
    #expect(await gate.waitForEntry() == text4)
    metrics.reset()
    await gate.release(text4)
    await running4.value
    #expect(!metrics.hasCachedRoot)
    #expect(metrics.displayRootRemaining(for: text4) == nil)

    let freshTaskID = try #require(
      metrics.asynchronousMeasurementTaskID(for: content4, partIDs: []))
    #expect(freshTaskID.sessionID != taskID4.sessionID)
    let runningFresh = Task { await metrics.measure(freshTaskID, partIDs: []) }
    #expect(await gate.waitForEntry() == text4)
    await gate.release(text4)
    await runningFresh.value
    #expect(metrics.displayRootRemaining(for: text4) == PostLength.remaining(text4))
  }

  @Test func subThresholdNonASCIIDispatchesOffMainShowsPlaceholderAndReturnsToSyncOnShrink()
    async throws
  {
    let syncCounter = Counter()
    let probe = AsyncProbe()
    let gate = MeasurementGate()
    let metrics = UnsentEditorMetrics(
      measureRemaining: syncCounter.measure,
      measureRemainingOffMain: { text in
        probe.recordStart(text: text, onMain: Self.currentThreadIsMain())
        await gate.pause(for: text)
        defer { probe.recordFinish() }
        return PostLength.remaining(text)
      })
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let validDate = now.addingTimeInterval(3600)

    // 140 common Han (420 UTF-8 bytes) stays synchronous with zero async work.
    let han140 = String(repeating: "中", count: 140)
    #expect(han140.utf8.count == 420)
    #expect(!UnsentEditorMetrics.requiresAsynchronousMeasurement(han140))
    let han140Content = UnsentContent.text(han140)
    #expect(metrics.asynchronousMeasurementTaskID(for: han140Content, partIDs: []) == nil)
    #expect(metrics.displayRootRemaining(for: han140) == 0)
    #expect(
      metrics.displayEligibility(for: han140Content, scheduled: false, partIDs: []) == .supported)
    #expect(syncCounter.total == 1)
    #expect(probe.state.withLock { $0.total } == 0)

    // Sub-4096 CJK+punctuation/URL, Kana, and Hangul texts all dispatch off-main.
    let cjkWithLink = String(repeating: "中", count: 475) + "。 https://example.com/cjk"
    let hanWithPunct = String(repeating: "漢", count: 1300) + "。"
    let kana = String(repeating: "あ", count: 1000)
    let hangul = String(repeating: "한", count: 1000)
    for sample in [cjkWithLink, hanWithPunct, kana, hangul] {
      #expect(sample.utf8.count <= UnsentEditorMetrics.asynchronousUTF8Threshold)
      #expect(UnsentEditorMetrics.requiresAsynchronousMeasurement(sample))
    }

    let partID = UUID()
    let content = threadContent(root: cjkWithLink, parts: [kana])
    let taskID = try #require(
      metrics.asynchronousMeasurementTaskID(for: content, partIDs: [partID]))
    #expect(
      taskID.segments == [
        .init(target: .root, text: cjkWithLink),
        .init(target: .threadPart(partID), text: kana),
      ])
    #expect(metrics.displayRootRemaining(for: cjkWithLink) == nil)
    #expect(metrics.displayThreadPartRemaining(id: partID, text: kana, partIDs: [partID]) == nil)
    #expect(metrics.displayEligibility(for: content, scheduled: false, partIDs: [partID]) == nil)
    #expect(
      metrics.isDisplaySaveDisabled(
        editable: true, hasRemoteChanges: true, content: content, scheduled: false,
        date: validDate, now: now, partIDs: [partID]))
    #expect(
      metrics.isDisplayPublishDisabled(
        canPublish: true, content: content, partIDs: [partID]))
    #expect(syncCounter.total == 1)

    let measureTask = Task { await metrics.measure(taskID, partIDs: [partID]) }
    #expect(await gate.waitForEntry() == cjkWithLink)
    await gate.release(cjkWithLink)
    #expect(await gate.waitForEntry() == kana)
    await gate.release(kana)
    await measureTask.value

    let snapshot = probe.state.withLock { $0 }
    #expect(snapshot.total == 2)
    #expect(snapshot.ranOnMain == [false, false])
    #expect(syncCounter.total == 1)
    #expect(metrics.displayRootRemaining(for: cjkWithLink) == PostLength.remaining(cjkWithLink))
    #expect(
      metrics.displayThreadPartRemaining(id: partID, text: kana, partIDs: [partID])
        == PostLength.remaining(kana))
    #expect(
      metrics.displayEligibility(for: content, scheduled: false, partIDs: [partID]) == .incomplete)

    // Re-editing root to another sub-4096 non-ASCII text restores the nil placeholder; shrinking
    // back to 140 Han while in-flight resolves synchronously and drops the stale async result.
    let reeditContent = UnsentContent.text(hanWithPunct)
    let reeditTaskID = try #require(
      metrics.asynchronousMeasurementTaskID(for: reeditContent, partIDs: []))
    #expect(metrics.displayRootRemaining(for: hanWithPunct) == nil)
    #expect(metrics.displayEligibility(for: reeditContent, scheduled: false, partIDs: []) == nil)

    let inFlight = Task { await metrics.measure(reeditTaskID, partIDs: []) }
    #expect(await gate.waitForEntry() == hanWithPunct)

    #expect(metrics.asynchronousMeasurementTaskID(for: han140Content, partIDs: []) == nil)
    #expect(metrics.displayRootRemaining(for: han140) == 0)
    #expect(
      metrics.displayEligibility(for: han140Content, scheduled: false, partIDs: []) == .supported)
    #expect(
      !metrics.isDisplaySaveDisabled(
        editable: true, hasRemoteChanges: true, content: han140Content, scheduled: false,
        date: validDate, now: now, partIDs: []))
    #expect(
      !metrics.isDisplayPublishDisabled(
        canPublish: true, content: han140Content, partIDs: []))
    let syncAfterShrink = syncCounter.total

    await gate.release(hanWithPunct)
    await inFlight.value
    #expect(metrics.displayRootRemaining(for: han140) == 0)
    #expect(syncCounter.total == syncAfterShrink)
    #expect(metrics.displayRootRemaining(for: hanWithPunct) == nil)

    // Synchronous API preserves direct synchronous measurement semantics.
    #expect(metrics.rootRemaining(for: hangul) == PostLength.remaining(hangul))
    #expect(syncCounter.total == syncAfterShrink + 1)
  }
}
