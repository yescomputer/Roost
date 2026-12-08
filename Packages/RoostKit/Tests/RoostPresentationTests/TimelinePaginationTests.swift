import SwiftUI
import Testing

@testable import RoostUI

struct TimelinePaginationTests {
  @Test(arguments: [ScrollPhase.interacting, .decelerating])
  func repeatedBottomSamplesStillOfferPagingAfterRefusal(_ phase: ScrollPhase) {
    var trigger = TimelinePaginationTrigger()
    let away = trigger.phaseChanged(from: .idle, to: phase, nearBottom: false)
    #expect(!away)
    for _ in 0..<3 {
      #expect(trigger.shouldLoadOlder(nearBottom: true, phase: phase))
    }
    #expect(!trigger.shouldLoadOlder(nearBottom: false, phase: phase))
  }

  @Test(arguments: [ScrollPhase.interacting, .decelerating])
  func phaseChangeOffersPagingWhenBottomGeometryArrivedBeforeTheUserPhase(_ phase: ScrollPhase) {
    var trigger = TimelinePaginationTrigger()
    #expect(!trigger.shouldLoadOlder(nearBottom: true, phase: .tracking))
    let offered = trigger.phaseChanged(from: .tracking, to: phase, nearBottom: true)
    #expect(offered)
  }

  @Test(arguments: [ScrollPhase.interacting, .decelerating])
  func endingAtBottomOffersPagingWithoutAFinalMovingGeometrySample(_ previous: ScrollPhase) {
    var trigger = TimelinePaginationTrigger()
    #expect(!trigger.shouldLoadOlder(nearBottom: false, phase: previous))
    let offered = trigger.phaseChanged(from: previous, to: .idle, nearBottom: true)
    #expect(offered)
    let away = trigger.phaseChanged(from: previous, to: .idle, nearBottom: false)
    #expect(!away)
    // Later layout changes while idle cannot keep offering pages.
    #expect(!trigger.shouldLoadOlder(nearBottom: true, phase: .idle))
  }

  @Test(arguments: [ScrollPhase.idle, .tracking, .animating])
  func layoutRestorationAndTouchWithoutScrollingDoNotOfferPaging(_ phase: ScrollPhase) {
    var trigger = TimelinePaginationTrigger()
    #expect(!trigger.shouldLoadOlder(nearBottom: true, phase: phase))
    let offered = trigger.phaseChanged(from: phase, to: .idle, nearBottom: true)
    #expect(!offered)
  }

  @Test func acceptedRequestCannotChainPagesOrRetryBeforeFailureIsProjected() {
    var trigger = TimelinePaginationTrigger()
    let began = trigger.phaseChanged(from: .idle, to: .interacting, nearBottom: true)
    #expect(began)
    trigger.didRequest()
    // The model may still display an idle snapshot after the job ends. This gesture has
    // already requested its page, regardless of when success or failure reaches the view.
    #expect(!trigger.shouldLoadOlder(nearBottom: true, phase: .interacting))
    let coasting = trigger.phaseChanged(from: .interacting, to: .decelerating, nearBottom: true)
    #expect(!coasting)
    #expect(!trigger.shouldLoadOlder(nearBottom: true, phase: .decelerating))
    let ended = trigger.phaseChanged(from: .decelerating, to: .idle, nearBottom: true)
    #expect(!ended)
    #expect(!trigger.shouldLoadOlder(nearBottom: true, phase: .idle))
    let next = trigger.phaseChanged(from: .idle, to: .interacting, nearBottom: true)
    #expect(next)
  }

  @Test func fastFlicksAndInterruptedDecelerationEachStartANewOpportunity() {
    var trigger = TimelinePaginationTrigger()
    trigger.didRequest()
    let flick = trigger.phaseChanged(from: .idle, to: .decelerating, nearBottom: true)
    #expect(flick)
    trigger.didRequest()
    let drag = trigger.phaseChanged(from: .decelerating, to: .interacting, nearBottom: true)
    #expect(drag)
  }
}
