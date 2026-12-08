import Foundation
import UIKit
import XCTest

final class RoostPerfTests: RoostUITestCase {
  @MainActor
  func testLaunchPerformance() {
    let app = application()
    measure(metrics: [XCTApplicationLaunchMetric()]) {
      app.launch()
    }
  }

  /// Cold launch to the first cached home rows: the first launch fills the cache, then each
  /// measured launch reads it without a refresh. The interval is the app's own
  /// `FirstTimelineRows` signpost, from app start to rows on screen.
  @MainActor
  func testCachedHomeLaunchPerformance() {
    let app = application()
    app.launchArguments += [
      "--roost-synthetic-timelines", "--roost-synthetic-timeline-size", "300",
    ]
    app.launch()
    signIn("100001", app: app)
    closeAccounts(app)
    let first = app.staticTexts[
      "Welcome to Roost. This is local synthetic data; no request is sent to X."
    ].firstMatch
    XCTAssertTrue(first.waitForExistence(timeout: 10))
    let options = XCTMeasureOptions()
    options.iterationCount = 5
    measure(
      metrics: [
        XCTOSSignpostMetric(
          subsystem: "yes.computer.roost", category: "launch", name: "FirstTimelineRows"),
        XCTApplicationLaunchMetric(),
      ], options: options
    ) {
      app.launch()
      XCTAssertTrue(first.waitForExistence(timeout: 10))
    }
  }

  /// Scrolling a long synthetic home timeline. The Simulator reports only the dragging and
  /// deceleration duration; hitch ratios need a device.
  @MainActor
  func testSyntheticTimelineScrollPerformance() {
    let app = application()
    app.launchArguments += [
      "--roost-synthetic-timelines", "--roost-synthetic-timeline-size", "300",
    ]
    app.launch()
    signIn("100001", app: app)
    closeAccounts(app)
    let timeline = app.scrollViews["timeline-page"].firstMatch
    XCTAssertTrue(timeline.waitForExistence(timeout: 10))
    let options = XCTMeasureOptions()
    options.invocationOptions = [.manuallyStop]
    options.iterationCount = 5
    measure(metrics: [XCTOSSignpostMetric.scrollingAndDecelerationMetric], options: options) {
      timeline.swipeUp(velocity: .fast)
      stopMeasuring()
      timeline.swipeDown(velocity: .fast)
    }
  }
}
