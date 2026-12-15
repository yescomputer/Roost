import Darwin
import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostPlatform
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

#if DEBUG
  @testable import RoostSynthetic

  private enum ScrollBenchProcessMetrics {
    static func mainThreadCPUNanos() -> UInt64 {
      clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    }

    static func residentMemoryMiB() -> Double {
      var info = task_vm_info_data_t()
      var count = mach_msg_type_number_t(
        MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
      let status = withUnsafeMutablePointer(to: &info) { ptr in
        unsafe ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
          unsafe task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
        }
      }
      guard status == KERN_SUCCESS else { return 0 }
      return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }
  }

  private struct ScrollPassMetrics: Encodable {
    let steps: Int
    let totalCPUMs: Double
    let medianStepCPUMs: Double
    let p95StepCPUMs: Double
    let maxStepCPUMs: Double
    let wallMs: Double
    let cellConfigurations: Int
    let selfSizingMeasurements: Int
    let applyInputCalls: Int
    let applyInputShortCircuits: Int
    let hostedRootEvaluations: Int
    let postContentEvaluations: Int
    let contentHeight: CGFloat
  }

  private struct ScrollIterationMetrics: Encodable {
    let run: Int
    let down: ScrollPassMetrics
    let up: ScrollPassMetrics
    let totalCPUMs: Double
    let totalWallMs: Double
    let memoryStartMiB: Double
    let memoryAfterDownMiB: Double
    let memoryEndMiB: Double
    let memoryDeltaMiB: Double
  }

  private struct AggregateStat: Encodable {
    let mean: Double
    let stdDev: Double
    let cvPercent: Double
    let min: Double
    let max: Double

    init(_ values: [Double]) {
      let n = Double(Swift.max(1, values.count))
      let avg = values.reduce(0, +) / n
      let variance =
        values.count > 1
        ? values.reduce(0) { $0 + ($1 - avg) * ($1 - avg) } / Double(values.count - 1)
        : 0
      let sd = variance.squareRoot()
      mean = avg
      stdDev = sd
      cvPercent = avg > 0 ? (sd / avg) * 100.0 : 0
      min = values.min() ?? 0
      max = values.max() ?? 0
    }
  }

  private actor BenchPreferenceStore: PreferenceStoring {
    private var deviceValues: [RoostDomain.PreferenceKey: String] = [
      .collapseLongPosts: "on",
      .postLineLimit: "10",
      .homeChrome: HomeChrome.titleAndTabs.rawValue,
    ]
    private var accountValues: [AccountID: [RoostDomain.PreferenceKey: String]] = [:]

    func synchronize(_ owner: AccountRef) async {}

    func read(_ scope: PreferenceScope, owner: AccountRef?) async throws -> PreferenceSnapshot {
      switch scope {
      case .device:
        return PreferenceSnapshot(scope: .device, values: deviceValues, issues: [])
      case .account(let id):
        return PreferenceSnapshot(
          scope: .account(id), values: accountValues[id] ?? [:], issues: [])
      }
    }

    func write(
      _ value: String, key: RoostDomain.PreferenceKey, scope: PreferenceScope, owner: AccountRef?
    ) async throws -> PreferenceSnapshot {
      switch scope {
      case .device:
        deviceValues[key] = value
        return PreferenceSnapshot(scope: .device, values: deviceValues, issues: [])
      case .account(let id):
        var current = accountValues[id] ?? [:]
        current[key] = value
        accountValues[id] = current
        return PreferenceSnapshot(scope: .account(id), values: current, issues: [])
      }
    }
  }

  private struct BenchHomeHostView: View {
    let account: AccountRef
    let reader: TimelineReader
    let images: any ImageLoading
    let preferences: PreferencesModel
    let navigation: SceneNavigation
    let chrome: ReadingChromeCoordinator
    let probeSink: DebugProbeSink

    var body: some View {
      NavigationStack {
        HomeTimelinePage(
          account: account,
          reader: reader,
          images: images,
          mediaEnvironment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          seen: nil,
          preferences: preferences,
          pinned: [],
          navigation: navigation,
          manage: {}
        )
        .navigationTitle("Home")
        .navigationBarTitleDisplayMode(.inline)
      }
      .transformEnvironment(\.readingServices) {
        $0.preferences = preferences
        $0.readingChromeCoordinator = chrome
      }
      .transformEnvironment(\.readingDiagnostics) {
        $0.debugProbeSink = probeSink
      }
      .readingTypography(preferences.textSize)
      .environment(\.dynamicTypeSize, .large)
      .environment(\.scenePhase, .active)
      .environment(\.timelinePageVisible, true)
    }
  }

  /// Opt-in repeatable home-timeline scroll cost benchmark.
  /// Run with:
  ///   ROOST_SCROLL_BENCH=1 ./scripts/test-ios.sh Roost-Unit --only-testing RoostTests/TimelineScrollBenchmarkTests
  /// Disabled by default so normal `Roost-Unit` runs are unaffected.
  /// Simulator numbers compare changes on the same build/host and do not represent physical-device
  /// frame rate, hitches, or power draw.
  @Suite(.serialized)
  @MainActor
  struct TimelineScrollBenchmarkTests {
    private let owner = AccountRef(
      id: AccountID(userID: "scroll-bench-reader"), sessionGeneration: 1)

    @Test(
      .enabled(if: ProcessInfo.processInfo.environment["ROOST_SCROLL_BENCH"] == "1"),
      .timeLimit(.minutes(5))
    )
    func homeTimeline300RowsDownAndUpScrollCostBenchmark() async throws {
      let images = SyntheticScrollBenchmarkImages()
      let source = SyntheticScrollBenchmarkSource()
      let preferences = PreferencesModel(store: BenchPreferenceStore())
      await preferences.loadDevice()
      preferences.select(owner)
      try await waitForNativeFrame {
        preferences.account == owner && preferences.accountState != .loading
      }

      // One untimed warmup iteration absorbs first-launch font/framework/SwiftUI graph cold caches
      // so the 5 measured iterations reflect steady-state repeatable cost.
      _ = try await runSingleIteration(
        runIndex: 0, source: source, images: images, preferences: preferences)
      for _ in 0..<8 { try await nextNativeFrame() }

      let repeats = 5
      var results: [ScrollIterationMetrics] = []
      results.reserveCapacity(repeats)
      for run in 1...repeats {
        let metrics = try await runSingleIteration(
          runIndex: run, source: source, images: images, preferences: preferences)
        results.append(metrics)
        for _ in 0..<8 { try await nextNativeFrame() }
      }

      func fmt(_ v: Double) -> String { unsafe String(format: "%.2f", v) }
      for r in results {
        print(
          """
          [SCROLL_BENCH][run=\(r.run)] \
          down(steps=\(r.down.steps) cpu=\(fmt(r.down.totalCPUMs))ms med=\(fmt(r.down.medianStepCPUMs))ms \
          p95=\(fmt(r.down.p95StepCPUMs))ms max=\(fmt(r.down.maxStepCPUMs))ms wall=\(fmt(r.down.wallMs))ms \
          cfg=\(r.down.cellConfigurations) size=\(r.down.selfSizingMeasurements) \
          apply=\(r.down.applyInputCalls)(\(r.down.applyInputShortCircuits)sc) \
          rootEval=\(r.down.hostedRootEvaluations) postEval=\(r.down.postContentEvaluations) \
          h=\(Int(r.down.contentHeight))) | \
          up(steps=\(r.up.steps) cpu=\(fmt(r.up.totalCPUMs))ms med=\(fmt(r.up.medianStepCPUMs))ms \
          p95=\(fmt(r.up.p95StepCPUMs))ms max=\(fmt(r.up.maxStepCPUMs))ms wall=\(fmt(r.up.wallMs))ms \
          cfg=\(r.up.cellConfigurations) size=\(r.up.selfSizingMeasurements) \
          apply=\(r.up.applyInputCalls)(\(r.up.applyInputShortCircuits)sc) \
          rootEval=\(r.up.hostedRootEvaluations) postEval=\(r.up.postContentEvaluations)) | \
          totalCPU=\(fmt(r.totalCPUMs))ms memEnd=\(fmt(r.memoryEndMiB))MiB memDelta=\(fmt(r.memoryDeltaMiB))MiB
          """)
      }

      let downCPU = AggregateStat(results.map(\.down.totalCPUMs))
      let downMed = AggregateStat(results.map(\.down.medianStepCPUMs))
      let downP95 = AggregateStat(results.map(\.down.p95StepCPUMs))
      let downMax = AggregateStat(results.map(\.down.maxStepCPUMs))
      let upCPU = AggregateStat(results.map(\.up.totalCPUMs))
      let upMed = AggregateStat(results.map(\.up.medianStepCPUMs))
      let upP95 = AggregateStat(results.map(\.up.p95StepCPUMs))
      let upMax = AggregateStat(results.map(\.up.maxStepCPUMs))
      let totalCPU = AggregateStat(results.map(\.totalCPUMs))
      let memEnd = AggregateStat(results.map(\.memoryEndMiB))

      print(
        """
        [SCROLL_BENCH][SUMMARY n=\(repeats) rows=\(SyntheticScrollBenchmark.rowCount) step=\(Int(SyntheticScrollBenchmark.stepSize))pt]
          downCPU:  mean=\(fmt(downCPU.mean))ms sd=\(fmt(downCPU.stdDev))ms cv=\(fmt(downCPU.cvPercent))% [\(fmt(downCPU.min))..\(fmt(downCPU.max))]
          downStep: med=\(fmt(downMed.mean))ms p95=\(fmt(downP95.mean))ms max=\(fmt(downMax.mean))ms
          upCPU:    mean=\(fmt(upCPU.mean))ms sd=\(fmt(upCPU.stdDev))ms cv=\(fmt(upCPU.cvPercent))% [\(fmt(upCPU.min))..\(fmt(upCPU.max))]
          upStep:   med=\(fmt(upMed.mean))ms p95=\(fmt(upP95.mean))ms max=\(fmt(upMax.mean))ms
          totalCPU: mean=\(fmt(totalCPU.mean))ms sd=\(fmt(totalCPU.stdDev))ms cv=\(fmt(totalCPU.cvPercent))% [\(fmt(totalCPU.min))..\(fmt(totalCPU.max))]
          memEnd:   mean=\(fmt(memEnd.mean))MiB sd=\(fmt(memEnd.stdDev))MiB [\(fmt(memEnd.min))..\(fmt(memEnd.max))]
        """)

      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      if let data = try? encoder.encode(results), let json = String(data: data, encoding: .utf8) {
        Attachment.record(json, named: "scroll-benchmark-results.json")
        print("ROOST_SCROLL_BENCHMARK_JSON=" + json)
      }

      #expect(results.count == repeats)
      #expect(results.allSatisfy { $0.down.steps > 80 && $0.up.steps > 80 })
      #expect(results.allSatisfy { $0.down.cellConfigurations > 200 })
    }

    private func runSingleIteration(
      runIndex: Int,
      source: SyntheticScrollBenchmarkSource,
      images: SyntheticScrollBenchmarkImages,
      preferences: PreferencesModel
    ) async throws -> ScrollIterationMetrics {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "roost-scroll-bench-\(UUID().uuidString)")
      defer { try? FileManager.default.removeItem(at: root) }

      let reader = TimelineReader(
        store: TimelineStore(), cache: try TimelineFileCache(root: root), source: source)
      let navigation = SceneNavigation()
      navigation.bind(owner)
      let chrome = ReadingChromeCoordinator(owner: owner)

      var hostedRootEvals = 0
      var postContentEvals = 0
      let probeSink = DebugProbeSink(viewStackDepth: { surface, _ in
        if surface == "TimelinePageView.HostedCell" {
          hostedRootEvals += 1
        } else if surface == "TimelinePostView.postContent" {
          postContentEvals += 1
        }
      })

      let host = UIHostingController(
        rootView: BenchHomeHostView(
          account: owner, reader: reader, images: images, preferences: preferences,
          navigation: navigation, chrome: chrome, probeSink: probeSink))
      let scene = try #require(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      let previousKey = scene.keyWindow
      let window = UIWindow(windowScene: scene)
      window.frame = CGRect(x: 0, y: 0, width: 430, height: 932)
      window.rootViewController = host
      window.makeKeyAndVisible()
      defer {
        window.isHidden = true
        window.rootViewController = nil
        previousKey?.makeKey()
      }

      do {
        try await waitForNativeFrame(timeout: .seconds(15)) {
          host.view.layoutIfNeeded()
          guard let cv = self.findActiveTimelineCollectionView(in: host.view) else { return false }
          return cv.numberOfSections > 0
            && cv.numberOfItems(inSection: 0) >= SyntheticScrollBenchmark.rowCount
            && !cv.visibleCells.isEmpty
        }
      } catch {
        let cv = findActiveTimelineCollectionView(in: host.view)
        Issue.record(
          "Benchmark load timeout: cv=\(cv != nil) sections=\(cv?.numberOfSections ?? -1) items=\(cv?.numberOfItems(inSection: 0) ?? -1) visible=\(cv?.visibleCells.count ?? -1)"
        )
        throw error
      }
      for _ in 0..<4 { try await nextNativeFrame() }

      let cv = try #require(findActiveTimelineCollectionView(in: host.view))
      let controller = try #require(findController(for: cv))

      let topOffset = -cv.adjustedContentInset.top
      cv.setContentOffset(CGPoint(x: 0, y: topOffset), animated: false)
      host.view.layoutIfNeeded()
      try await nextNativeFrame()

      let memStart = ScrollBenchProcessMetrics.residentMemoryMiB()

      // Pass 1: Scroll top -> bottom (unmeasured heights)
      controller.resetScrollMetricsCounters()
      hostedRootEvals = 0
      postContentEvals = 0
      let downStartWall = ContinuousClock.now
      let downStartCPU = ScrollBenchProcessMetrics.mainThreadCPUNanos()
      var downStepCPUs: [Double] = []
      var currentY = topOffset
      var downSteps = 0
      while downSteps < 500 {
        let maxY = max(
          topOffset, cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
        if currentY >= maxY - 1.0 && downSteps > 0 { break }
        currentY = min(currentY + SyntheticScrollBenchmark.stepSize, maxY)
        let stepStart = ScrollBenchProcessMetrics.mainThreadCPUNanos()
        cv.setContentOffset(CGPoint(x: 0, y: currentY), animated: false)
        host.view.layoutIfNeeded()
        try await nextNativeFrame()
        let stepEnd = ScrollBenchProcessMetrics.mainThreadCPUNanos()
        downStepCPUs.append(Double(stepEnd - stepStart) / 1_000_000.0)
        downSteps += 1
      }
      let downEndCPU = ScrollBenchProcessMetrics.mainThreadCPUNanos()
      let downWallMs = durationMs(downStartWall.duration(to: .now))
      let downTotalCPUMs = Double(downEndCPU - downStartCPU) / 1_000_000.0
      let downMetrics = ScrollPassMetrics(
        steps: downSteps,
        totalCPUMs: downTotalCPUMs,
        medianStepCPUMs: percentile(downStepCPUs, p: 0.50),
        p95StepCPUMs: percentile(downStepCPUs, p: 0.95),
        maxStepCPUMs: downStepCPUs.max() ?? 0,
        wallMs: downWallMs,
        cellConfigurations: controller.cellConfigurationCount,
        selfSizingMeasurements: controller.selfSizingMeasurementCount,
        applyInputCalls: controller.applyInputCount,
        applyInputShortCircuits: controller.applyInputShortCircuitCount,
        hostedRootEvaluations: hostedRootEvals,
        postContentEvaluations: postContentEvals,
        contentHeight: cv.contentSize.height)

      let memAfterDown = ScrollBenchProcessMetrics.residentMemoryMiB()
      for _ in 0..<4 { try await nextNativeFrame() }

      // Pass 2: Scroll bottom -> top (measured heights cached, cell reuse)
      controller.resetScrollMetricsCounters()
      hostedRootEvals = 0
      postContentEvals = 0
      let upStartWall = ContinuousClock.now
      let upStartCPU = ScrollBenchProcessMetrics.mainThreadCPUNanos()
      var upStepCPUs: [Double] = []
      var upSteps = 0
      while upSteps < 500 {
        if currentY <= topOffset + 1.0 && upSteps > 0 { break }
        currentY = max(currentY - SyntheticScrollBenchmark.stepSize, topOffset)
        let stepStart = ScrollBenchProcessMetrics.mainThreadCPUNanos()
        cv.setContentOffset(CGPoint(x: 0, y: currentY), animated: false)
        host.view.layoutIfNeeded()
        try await nextNativeFrame()
        let stepEnd = ScrollBenchProcessMetrics.mainThreadCPUNanos()
        upStepCPUs.append(Double(stepEnd - stepStart) / 1_000_000.0)
        upSteps += 1
      }
      let upEndCPU = ScrollBenchProcessMetrics.mainThreadCPUNanos()
      let upWallMs = durationMs(upStartWall.duration(to: .now))
      let upTotalCPUMs = Double(upEndCPU - upStartCPU) / 1_000_000.0
      let upMetrics = ScrollPassMetrics(
        steps: upSteps,
        totalCPUMs: upTotalCPUMs,
        medianStepCPUMs: percentile(upStepCPUs, p: 0.50),
        p95StepCPUMs: percentile(upStepCPUs, p: 0.95),
        maxStepCPUMs: upStepCPUs.max() ?? 0,
        wallMs: upWallMs,
        cellConfigurations: controller.cellConfigurationCount,
        selfSizingMeasurements: controller.selfSizingMeasurementCount,
        applyInputCalls: controller.applyInputCount,
        applyInputShortCircuits: controller.applyInputShortCircuitCount,
        hostedRootEvaluations: hostedRootEvals,
        postContentEvaluations: postContentEvals,
        contentHeight: cv.contentSize.height)

      let memEnd = ScrollBenchProcessMetrics.residentMemoryMiB()
      return ScrollIterationMetrics(
        run: runIndex,
        down: downMetrics,
        up: upMetrics,
        totalCPUMs: downTotalCPUMs + upTotalCPUMs,
        totalWallMs: downWallMs + upWallMs,
        memoryStartMiB: memStart,
        memoryAfterDownMiB: memAfterDown,
        memoryEndMiB: memEnd,
        memoryDeltaMiB: memEnd - memStart)
    }

    private func durationMs(_ duration: Duration) -> Double {
      Double(duration.components.seconds) * 1000.0
        + Double(duration.components.attoseconds) / 1e15
    }

    private func percentile(_ values: [Double], p: Double) -> Double {
      guard !values.isEmpty else { return 0 }
      let sorted = values.sorted()
      let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
      return sorted[idx]
    }

    private func findAllCollectionViews(in view: UIView) -> [UICollectionView] {
      let own = (view as? UICollectionView).map { [$0] } ?? []
      return own + view.subviews.flatMap(findAllCollectionViews)
    }

    private func findActiveTimelineCollectionView(in view: UIView) -> UICollectionView? {
      findAllCollectionViews(in: view).first {
        !$0.isHidden && $0.superview != nil && $0.accessibilityIdentifier == "timeline-page"
      }
    }

    private func findController(for cv: UICollectionView) -> TimelineCollectionViewController? {
      var responder: UIResponder? = cv.next
      while let current = responder {
        if let controller = current as? TimelineCollectionViewController { return controller }
        responder = current.next
      }
      return nil
    }
  }
#endif
