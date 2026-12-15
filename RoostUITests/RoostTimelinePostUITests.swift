import Foundation
import UIKit
import Vision
import XCTest

final class RoostTimelinePostUITests: RoostUITestCase {
  @MainActor
  func testPostFocusedScopeKeepsCoreTabsAndRemovesRetiredEntrances() {
    let app = syntheticReader()
    for title in ["Home", "Search", "Notifications", "Bookmarks"] {
      XCTAssertTrue(app.tabBars.buttons[title].exists)
    }
    XCTAssertEqual(app.tabBars.buttons.count, 4)
    openAccountDrawer(app)
    for identifier in [
      "me-history", "me-messages", "me-lists", "me-communities", "me-drafts", "me-settings",
      "open-about",
    ] {
      XCTAssertTrue(app.buttons[identifier].exists)
    }
    XCTAssertFalse(app.descendants(matching: .any)["open-messages"].exists)
    openSettings(app)
    for _ in 0..<3 { app.swipeUp() }
    XCTAssertTrue(app.buttons["open-backup"].exists)
    XCTAssertFalse(app.descendants(matching: .any)["open-notification-checks"].exists)
    XCTAssertFalse(app.descendants(matching: .any)["setting-notification-checks"].exists)
    openTab("Notifications", app: app)
    XCTAssertTrue(
      app.descendants(matching: .any)["timeline-notification"].firstMatch.waitForExistence(
        timeout: 10))
  }

  @MainActor
  func testPostActionsKeepNativeSelectionAndVisibleCountsWithoutSpokenOverrides() {
    let app = syntheticReader()
    let like = app.buttons.matching(identifier: "post-like").firstMatch
    XCTAssertTrue(like.waitForExistence(timeout: 5))
    XCTAssertFalse(like.isSelected)
    XCTAssertEqual(like.label, "Like")
    XCTAssertEqual(like.value as? String, "12")
    like.tap()
    let confirmed = XCTNSPredicateExpectation(
      predicate: NSPredicate(
        format: "selected == YES AND label == %@ AND value == %@", "Unlike", "13"), object: like)
    XCTAssertEqual(XCTWaiter.wait(for: [confirmed], timeout: 10), .completed)
    like.tap()
    let reverted = XCTNSPredicateExpectation(
      predicate: NSPredicate(
        format: "selected == NO AND label == %@ AND value == %@", "Like", "12"), object: like)
    XCTAssertEqual(XCTWaiter.wait(for: [reverted], timeout: 10), .completed)
    XCTAssertFalse(app.alerts.firstMatch.exists)
  }

  /// The focused post's repost control on the reader's own synthetic post.
  @MainActor
  private func ownPostRepost(_ app: XCUIApplication) -> XCUIElement {
    launchSyntheticPost("800002", app: app)
    let repost = app.buttons.matching(identifier: "post-repost").firstMatch
    XCTAssertTrue(repost.waitForExistence(timeout: 10))
    XCTAssertFalse(repost.isSelected)
    XCTAssertEqual(repost.label, "Repost or quote")
    return repost
  }

  @MainActor
  private func choose(_ title: String, from repost: XCUIElement, app: XCUIApplication) {
    repost.tap()
    let choice = app.buttons[title].firstMatch
    XCTAssertTrue(choice.waitForExistence(timeout: 5))
    choice.tap()
  }

  @MainActor
  private func wait(_ element: XCUIElement, _ format: String, _ arguments: Any...) -> Bool {
    let expectation = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: format, argumentArray: arguments), object: element)
    return XCTWaiter.wait(for: [expectation], timeout: 15) == .completed
  }

  /// A repost X is slow to confirm shows as reposted at once and says it waits; it cannot be
  /// pressed again until X answers, and undoing it shows and waits the same way.
  @MainActor
  func testSlowRepostWaitsVisiblyThenConfirmsAndUndoes() {
    let app = syntheticReader(["--roost-synthetic-post-write-slow"])
    let repost = ownPostRepost(app)
    choose("Repost", from: repost, app: app)
    XCTAssertTrue(
      wait(
        repost, "selected == YES AND label == %@ AND value CONTAINS %@", "Undo repost or quote",
        "Waiting for X to confirm"))
    XCTAssertFalse(repost.isEnabled)
    keep(app, "Repost waiting for X")
    XCTAssertTrue(
      wait(
        repost, "selected == YES AND label == %@ AND NOT (value CONTAINS %@)",
        "Undo repost or quote", "Waiting"))
    XCTAssertTrue(repost.isEnabled)
    XCTAssertFalse(app.descendants(matching: .any)["interaction-unknown"].exists)
    XCTAssertFalse(app.descendants(matching: .any)["interaction-failure"].exists)
    keep(app, "Repost confirmed by X")
    choose("Undo repost", from: repost, app: app)
    XCTAssertTrue(
      wait(
        repost, "selected == NO AND label == %@ AND value CONTAINS %@", "Repost or quote",
        "Waiting for X to confirm"))
    XCTAssertTrue(
      wait(
        repost, "selected == NO AND label == %@ AND NOT (value CONTAINS %@)", "Repost or quote",
        "Waiting"))
  }

  /// A repost whose answer was lost fails for a retry instead of locking the control: the post
  /// shows what X last confirmed, the failure notice offers Retry, and the control can repost
  /// again (the write is idempotent).
  @MainActor
  func testRepostWithALostAnswerFailsAndCanBeSentAgain() {
    let app = syntheticReader(["--roost-synthetic-post-write-unknown-applied"])
    let repost = ownPostRepost(app)
    choose("Repost", from: repost, app: app)
    let notice = app.descendants(matching: .any)["interaction-failure"].firstMatch
    XCTAssertTrue(notice.waitForExistence(timeout: 15))
    XCTAssertTrue(
      wait(
        repost, "selected == NO AND label == %@ AND NOT (value CONTAINS %@)", "Repost or quote",
        "Waiting"))
    XCTAssertFalse(app.descendants(matching: .any)["interaction-unknown"].exists)
    XCTAssertTrue(repost.isEnabled)
    keep(app, "Repost with a lost answer can be retried")
    repost.tap()
    XCTAssertTrue(app.buttons["Repost"].firstMatch.waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["repost-check-result"].exists)
    keep(app, "The control offers a repost again")
  }

  @MainActor
  func testSyntheticOfflineHomeLoadsOnceTheNetworkReturns() {
    let app = syntheticReader(["--roost-synthetic-timeline-size", "100"])
    app.terminate()
    // Reopen a signed-in namespace with stale cache so the first failed read starts the window.
    app.launchArguments += ["--roost-synthetic-offline", "--roost-synthetic-stale-snapshots"]
    app.launch()
    XCTAssertTrue(app.staticTexts[welcome].firstMatch.waitForExistence(timeout: 8))
    /// The navigation subtitle has no separate XCTest element, so its rendered text is read.
    func headerText() -> String {
      guard let pixels = XCUIScreen.main.screenshot().image.cgImage else {
        XCTFail("The navigation subtitle requires a native screen capture")
        return ""
      }
      let request = VNRecognizeTextRequest()
      request.recognitionLevel = .accurate
      request.recognitionLanguages = ["en-US"]
      request.regionOfInterest = CGRect(x: 0, y: 0.7, width: 1, height: 0.3)
      do {
        try VNImageRequestHandler(cgImage: pixels).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
          .joined(separator: " ")
      } catch {
        XCTFail("Could not read the rendered navigation title: \(error)")
        return ""
      }
    }
    // Offline keeps its strip above the posts, with the saved-content note beside it.
    let offline = app.descendants(matching: .any)["timeline-offline"].firstMatch
    XCTAssertTrue(offline.waitForExistence(timeout: 8))
    XCTAssertTrue(app.descendants(matching: .any)["timeline-saved-content"].firstMatch.exists)
    XCTAssertFalse(app.staticTexts["Content unavailable"].exists)
    keep(app, "Offline home")
    // Nothing is tapped: the returning path alone makes the page read again, and a fresh read
    // leaves neither the strip nor a saved-content subtitle.
    XCTAssertTrue(offline.waitForNonExistence(timeout: 30))
    XCTAssertTrue(
      waitForCondition(timeout: 30) {
        let text = headerText()
        return text.contains("Home") && !text.contains("Showing cached content")
      })
    openTab("Home", app: app)
    XCTAssertTrue(app.staticTexts[welcome].firstMatch.exists)
    keep(app, "Home after the network returned")
  }

  /// Following has a gap between two posts. Filling it fails once: both posts stay and the
  /// failure shows at the gap. The retry puts the missing post between them (TIMELINE-01 / 10).
  @MainActor
  func testSyntheticFollowingGapKeepsPostsWhenItFailsAndFillsOnRetry() {
    let app = syntheticReader()
    app.buttons["home-feed-latest"].tap()
    let newest = app.staticTexts["A third synthetic post for keyboard reading."].firstMatch
    let oldest = app.staticTexts[welcome].firstMatch
    let middle = app.staticTexts["Quoting a synthetic post."].firstMatch
    XCTAssertTrue(newest.waitForExistence(timeout: 10))
    XCTAssertTrue(oldest.exists)
    XCTAssertFalse(middle.exists)
    let gap = app.buttons["Load more"].firstMatch
    XCTAssertTrue(gap.waitForExistence(timeout: 5))
    gap.tap()
    let failure = app.staticTexts["Unable to load updates. Please try again."].firstMatch
    XCTAssertTrue(failure.waitForExistence(timeout: 5))
    // After the failure the gap's control offers a retry in its place.
    let retry = app.buttons["Retry"].firstMatch
    XCTAssertTrue(retry.waitForExistence(timeout: 5))
    XCTAssertTrue(newest.exists && oldest.exists)
    XCTAssertFalse(gap.exists)
    XCTAssertFalse(middle.exists)
    keep(app, "Gap failure keeps both posts")
    retry.tap()
    XCTAssertTrue(middle.waitForExistence(timeout: 5))
    XCTAssertFalse(failure.exists)
    XCTAssertFalse(gap.exists || retry.exists)
    XCTAssertLessThan(newest.frame.minY, middle.frame.minY)
    XCTAssertLessThan(middle.frame.minY, oldest.frame.minY)
    keep(app, "Gap filled in place")
  }

  /// Leaving the home tab closes its page and returning reopens it from the snapshot; the post
  /// that was at the top of the screen comes back to about the same place and stays there when
  /// the "Showing cached content" notice goes after the refresh (TIMELINE-11).
  @MainActor
  func testSyntheticHomeReturnsToItsReadingPositionAfterSwitchingTabs() {
    let app = application()
    app.launchArguments += [
      "--roost-synthetic-timelines", "--roost-synthetic-timeline-size", "80",
      // The reopened snapshot reads as old: its notice comes and goes while the position returns.
      "--roost-synthetic-stale-snapshots",
    ]
    app.launch()
    signIn("100001", app: app)
    closeAccounts(app)
    XCTAssertTrue(app.staticTexts[welcome].firstMatch.waitForExistence(timeout: 10))
    let page = timelinePage(app)
    XCTAssertTrue(page.exists)
    for _ in 0..<6 { page.swipeUp() }
    // Revealing the hidden tab bar itself scrolls. Capture the departure position only after
    // that user gesture, so the comparison measures tab restoration rather than the reveal.
    let departureTab = revealTab("Search", app: app)
    XCTAssertTrue(departureTab.isHittable)
    let reading = settledTopPost(page, app: app)
    XCTAssertNotNil(reading)
    keep(app, "Home before switching tabs")
    openTab("Search", app: app)
    let generated = NSPredicate(format: "label BEGINSWITH %@", "Generated synthetic post ")
    XCTAssertFalse(app.staticTexts.matching(generated).firstMatch.waitForExistence(timeout: 2))
    openTab("Home", app: app)
    // The notice leaving once the refresh ends must not rebuild the page at its top.
    let saved = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"),
      object: app.staticTexts["Showing cached content"])
    XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed)
    var after = topGeneratedPost(page, app: app)
    XCTAssertTrue(
      waitForCondition(timeout: 10) {
        after = self.topGeneratedPost(page, app: app)
        guard let after, let reading else { return false }
        return after.label == reading.label && abs(after.offset - reading.offset) < 60
      })
    keep(app, "Home after returning")
    XCTAssertEqual(after?.label, reading?.label)
    if let after, let reading { XCTAssertLessThan(abs(after.offset - reading.offset), 60) }
  }

  @MainActor
  func testNativeNavigationRemainsReachableAtLargestChineseSizeInDarkLandscape() {
    let app = syntheticReader([
      "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
      "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
    ])
    defer {
      XCUIDevice.shared.orientation = .portrait
      app.terminate()
    }
    openSettings(app)
    let appearancePage = app.buttons["open-appearance-settings"]
    for _ in 0..<8 where !appearancePage.isHittable { app.swipeUp() }
    XCTAssertTrue(appearancePage.isHittable)
    appearancePage.tap()
    let appearance = app.buttons["setting-appearance"].firstMatch
    for _ in 0..<5 where !appearance.isHittable { app.swipeUp() }
    XCTAssertTrue(appearance.isHittable)
    appearance.tap()
    app.buttons["深色"].firstMatch.tap()
    app.navigationBars.buttons.firstMatch.tap()
    let preferences = app.buttons["open-account-preferences"]
    for _ in 0..<8 where !preferences.isHittable { app.swipeDown() }
    preferences.tap()
    XCTAssertTrue(app.buttons["setting-replySort"].firstMatch.waitForExistence(timeout: 5))
    app.navigationBars.buttons.firstMatch.tap()
    openOwnProfile(app)
    let edit = app.buttons["profile-edit"]
    let more = app.buttons["profile-more-actions"]
    for _ in 0..<5 where !more.isHittable { app.swipeUp() }
    XCTAssertTrue(edit.waitForExistence(timeout: 10))
    XCTAssertTrue(more.isHittable)
    XCTAssertGreaterThanOrEqual(more.frame.height, 44)
    keep(app, "Chinese largest text and dark profile actions")
    more.tap()
    XCTAssertTrue(app.buttons["关于此账号"].firstMatch.waitForExistence(timeout: 5))
    app.buttons["关于此账号"].firstMatch.tap()
    XCTAssertTrue(
      app.buttons["Done"].waitForExistence(timeout: 10)
        || app.buttons["完成"].exists)
    (app.buttons["完成"].exists ? app.buttons["完成"] : app.buttons["Done"]).tap()
    XCUIDevice.shared.orientation = .landscapeLeft
    XCTAssertTrue(waitForCondition(timeout: 5) { app.frame.width > app.frame.height })
    let page = timelinePage(app)
    for _ in 0..<10 where !more.isHittable {
      let top = app.navigationBars.firstMatch.frame.maxY + 8
      let bottom = app.tabBars.firstMatch.frame.minY - 8
      let middle = (top + bottom) / 2
      let distance = min(abs(more.frame.midY - middle), (bottom - top) * 0.5)
      let direction: CGFloat = more.frame.midY > middle ? -1 : 1
      let origin = app.coordinate(withNormalizedOffset: .zero)
      let start = origin.withOffset(
        CGVector(dx: page.frame.midX, dy: middle - direction * distance / 2))
      let end = origin.withOffset(
        CGVector(dx: page.frame.midX, dy: middle + direction * distance / 2))
      start.press(forDuration: 0.1, thenDragTo: end)
    }
    XCTAssertTrue(more.isHittable)
    XCTAssertLessThanOrEqual(more.frame.maxX, app.frame.maxX)
    keep(app, "Chinese largest text profile in dark landscape")
    XCUIDevice.shared.orientation = .portrait
    openTab("Notifications", app: app)
    let categories = app.buttons["notification-tabs"]
    XCTAssertTrue(categories.waitForExistence(timeout: 5))
    XCTAssertTrue(categories.isHittable)
    categories.tap()
    XCTAssertTrue(app.buttons["提及"].firstMatch.waitForExistence(timeout: 5))
    app.buttons["提及"].firstMatch.tap()
    keep(app, "Notification categories remain reachable at largest Chinese size")
  }

  /// Entering a reply detail from the timeline preheats the focal body for Frame 0; a recoverable
  /// network failure keeps the focal post at the same position with in-place Retry, and inserting
  /// ancestors on retry preserves the focal post's position without jumping to the top.
  @MainActor
  func testReplyDetailPreheatKeepsFocalThroughRecoverableFailureAndAncestorsOnRetry() {
    let app = application()
    app.launchArguments += [
      "--roost-synthetic-timelines", "--roost-synthetic-signed-in", "100001",
      "--roost-synthetic-detail-retry",
    ]
    app.launch()
    let focalText = "Focal reply body readable immediately from timeline preheat."
    let timelineRow = app.staticTexts[focalText].firstMatch
    XCTAssertTrue(timelineRow.waitForExistence(timeout: 10))
    timelineRow.tap()

    let detail = app.staticTexts[focalText].firstMatch
    XCTAssertTrue(detail.waitForExistence(timeout: 5))
    let beforeFailureY = detail.frame.minY

    let retry = app.buttons["timeline-retry"].firstMatch
    XCTAssertTrue(retry.waitForExistence(timeout: 10))
    XCTAssertTrue(detail.exists)
    XCTAssertEqual(detail.frame.minY, beforeFailureY, accuracy: 6)
    keep(app, "Preheated reply detail survives recoverable failure in place")

    retry.tap()
    let childReply = app.staticTexts["Child reply below the focal reply after retry."].firstMatch
    XCTAssertTrue(childReply.waitForExistence(timeout: 10))
    XCTAssertTrue(detail.exists)
    XCTAssertEqual(detail.frame.minY, beforeFailureY, accuracy: 24)
    keep(app, "Retry inserts ancestors above focal without jumping")

    let page = timelinePage(app)
    let ancestor = app.staticTexts["Ancestor one in the synthetic conversation thread."].firstMatch
    for _ in 0..<4 where !ancestor.isHittable { page.swipeDown() }
    XCTAssertTrue(ancestor.exists)
  }

  /// Home reading position regression: rapid For You <-> Following switches, expanding and liking
  /// a near-bottom long post, and terminating + relaunching all preserve occurrence identity,
  /// on-screen offset, and subsequent visible order (TIMELINE-11).
  @MainActor
  func testHomeReadingPositionSurvivesRapidFeedSwitchNearBottomLongPostAndRelaunch() {
    let runID = UUID()
    let app = application(runID: runID)
    app.launchArguments += [
      "--roost-synthetic-timelines", "--roost-synthetic-signed-in", "100001",
      "--roost-synthetic-timeline-size", "80", "--roost-synthetic-long-home-posts",
    ]
    app.launch()
    XCTAssertTrue(app.staticTexts[welcome].firstMatch.waitForExistence(timeout: 10))
    let page = timelinePage(app)
    XCTAssertTrue(page.exists)

    // Positions are measured from the feed strip's lower edge, the top of what can be read:
    // the bars hide while reading and return on a switch, and a restored post keeps its place
    // below them rather than below the top of the screen.
    // One snapshot of the page: lazy rows can be recycled between listing posts and reading
    // each one's frame, which lost the element mid-query.
    func visibleOrderedPosts(prefix: String) -> [(label: String, offset: CGFloat)] {
      let top = max(page.frame.minY, app.buttons["home-feed-ranked"].firstMatch.frame.maxY)
      let tabBar = app.tabBars.firstMatch
      guard let snapshot = try? page.snapshot() else { return [] }
      let bounds = snapshot.frame
      let bottom = tabBar.exists ? min(bounds.maxY, tabBar.frame.minY) : bounds.maxY
      var posts: [(String, CGRect)] = []
      var pending: [any XCUIElementSnapshot] = [snapshot]
      while let next = pending.popLast() {
        if next.elementType == .staticText, next.label.hasPrefix(prefix) {
          posts.append((next.label, next.frame))
        }
        pending.append(contentsOf: next.children)
      }
      return
        posts
        .filter { $0.1.maxY > top + 12 && $0.1.minY < bottom - 12 }
        .sorted { $0.1.minY < $1.1.minY }
        .map { ($0.0, $0.1.minY - top) }
    }

    func settledPosts(prefix: String) -> [(label: String, offset: CGFloat)] {
      var previous = visibleOrderedPosts(prefix: prefix)
      var lastChange = ContinuousClock.now
      XCTAssertTrue(
        waitForCondition(timeout: 10) {
          let current = visibleOrderedPosts(prefix: prefix)
          guard let first = current.first else { return false }
          if first.label != previous.first?.label
            || abs(first.offset - (previous.first?.offset ?? 0)) >= 1
          {
            previous = current
            lastChange = .now
          }
          return lastChange.duration(to: .now) >= .seconds(1)
        })
      return previous
    }

    // 1. Scroll For You and Following to distinct positions, then bounce rapidly between them.
    for _ in 0..<5 { page.swipeUp() }
    let forYouBefore = settledPosts(prefix: "Generated synthetic post ")
    XCTAssertGreaterThanOrEqual(forYouBefore.count, 2)

    selectHomeFeed("home-feed-latest", app: app)
    let followingPredicate = NSPredicate(
      format: "label BEGINSWITH %@", "Following synthetic post ")
    XCTAssertTrue(
      app.staticTexts.matching(followingPredicate).firstMatch.waitForExistence(timeout: 10))
    for _ in 0..<4 { page.swipeUp() }
    let followingBefore = settledPosts(prefix: "Following synthetic post ")
    XCTAssertGreaterThanOrEqual(followingBefore.count, 2)

    selectHomeFeed("home-feed-ranked", app: app)
    selectHomeFeed("home-feed-latest", app: app)
    selectHomeFeed("home-feed-ranked", app: app)

    let forYouAfterBounce = settledPosts(prefix: "Generated synthetic post ")
    XCTAssertEqual(forYouAfterBounce.first?.label, forYouBefore.first?.label)
    if let after = forYouAfterBounce.first, let before = forYouBefore.first {
      XCTAssertLessThan(abs(after.offset - before.offset), 60)
    }
    XCTAssertEqual(
      Array(forYouAfterBounce.prefix(2).map(\.label)),
      Array(forYouBefore.prefix(2).map(\.label)))

    selectHomeFeed("home-feed-latest", app: app)
    let followingAfterBounce = settledPosts(prefix: "Following synthetic post ")
    XCTAssertEqual(followingAfterBounce.first?.label, followingBefore.first?.label)
    if let after = followingAfterBounce.first, let before = followingBefore.first {
      XCTAssertLessThan(abs(after.offset - before.offset), 60)
    }
    XCTAssertEqual(
      Array(followingAfterBounce.prefix(2).map(\.label)),
      Array(followingBefore.prefix(2).map(\.label)))

    // 2. On For You, locate a collapsed long post near the bottom of the screen, expand it, and like it.
    selectHomeFeed("home-feed-ranked", app: app)
    _ = settledPosts(prefix: "Generated synthetic post ")

    var expandButton: XCUIElement?
    let tabBar = app.tabBars.firstMatch
    let visibleBottom = tabBar.exists ? min(page.frame.maxY, tabBar.frame.minY) : page.frame.maxY
    for _ in 0..<8 {
      let candidates = app.buttons.matching(identifier: "post-expand")
        .allElementsBoundByAccessibilityElement
      if let nearBottom = candidates.first(where: {
        // In the lower half, with room below for the lines it reveals, Show less and the
        // action bar, so the expanded post can still be liked without scrolling.
        $0.isHittable && $0.frame.midY >= page.frame.midY && $0.frame.maxY <= visibleBottom - 220
      }) {
        expandButton = nearBottom
        break
      }
      page.swipeUp()
    }
    let expand = try! XCTUnwrap(expandButton, "Expected a collapsed long post near screen bottom")
    let beforeExpand = settledPosts(prefix: "Generated synthetic post ")
    expand.tap()
    let showLess = app.buttons.matching(NSPredicate(format: "label == %@", "Show less")).firstMatch
    XCTAssertTrue(showLess.waitForExistence(timeout: 5))
    let afterExpand = settledPosts(prefix: "Generated synthetic post ")
    XCTAssertEqual(afterExpand.first?.label, beforeExpand.first?.label)
    if let after = afterExpand.first, let before = beforeExpand.first {
      XCTAssertLessThan(abs(after.offset - before.offset), 24)
    }
    XCTAssertEqual(
      Array(afterExpand.prefix(2).map(\.label)), Array(beforeExpand.prefix(2).map(\.label)))

    // Like the expanded post near the bottom and confirm top anchor & expansion survive.
    // Show more ends the collapsed text and Show less sits under the whole text: they are
    // separate controls, so the expanded post is found from Show less.
    let like = app.buttons.matching(identifier: "post-like").allElementsBoundByAccessibilityElement
      .filter { $0.isHittable && $0.frame.minY >= showLess.frame.minY - 24 }
      .min { $0.frame.minY < $1.frame.minY }
    let targetLike = try! XCTUnwrap(like)
    let wasSelected = targetLike.isSelected
    targetLike.tap()
    XCTAssertTrue(waitForCondition(timeout: 10) { targetLike.isSelected != wasSelected })
    XCTAssertTrue(showLess.exists)
    let afterLike = settledPosts(prefix: "Generated synthetic post ")
    XCTAssertEqual(afterLike.first?.label, beforeExpand.first?.label)
    if let after = afterLike.first, let before = beforeExpand.first {
      XCTAssertLessThan(abs(after.offset - before.offset), 24)
    }

    // 3. Terminate and relaunch under the same runID namespace and continue reading from the same anchor.
    let beforeRelaunch = settledPosts(prefix: "Generated synthetic post ")
    app.terminate()
    app.launch()
    XCTAssertTrue(page.waitForExistence(timeout: 10))
    let afterRelaunch = settledPosts(prefix: "Generated synthetic post ")
    XCTAssertEqual(afterRelaunch.first?.label, beforeRelaunch.first?.label)
    if let after = afterRelaunch.first, let before = beforeRelaunch.first {
      XCTAssertLessThan(abs(after.offset - before.offset), 60)
    }
    XCTAssertEqual(
      Array(afterRelaunch.prefix(2).map(\.label)), Array(beforeRelaunch.prefix(2).map(\.label)))
    keep(app, "Home reading position preserved after relaunch")
  }

  /// Post detail exposes explicit Copy translation only while the current focal post shows a
  /// translation, while Copy Text continues copying the original text.
  @MainActor
  func testFocalPostDetailCopyTranslationAndCopyOriginal() {
    let app = syntheticReader()
    launchSyntheticPost("800005", app: app)
    let originalText = "今日は新しい合成データで Roost を試しました。"
    let translatedText = "Tried Roost with new synthetic data today."

    func assertReplyPastes(_ expected: String) {
      app.buttons["reply"].firstMatch.tap()
      let editor = app.textViews["composer-text"]
      XCTAssertTrue(editor.waitForExistence(timeout: 5))
      editor.tap()
      let paste = app.menuItems["Paste"].firstMatch
      XCTAssertTrue(paste.waitForExistence(timeout: 5))
      paste.tap()
      XCTAssertEqual(editor.value as? String, expected)
      app.buttons["composer-close"].tap()
      app.buttons["composer-discard"].firstMatch.tap()
      XCTAssertTrue(editor.waitForNonExistence(timeout: 5))
    }

    func openSharingMenu() {
      revealPostActions(app)
      let sharing = app.buttons["post-sharing-menu"].firstMatch
      XCTAssertTrue(sharing.waitForExistence(timeout: 5))
      sharing.tap()
    }

    // Translations show by default: the post opens in X's translation, and the link returns
    // it to the original, which hides Copy translation.
    let translate = app.buttons["translate"].firstMatch
    XCTAssertTrue(translate.waitForExistence(timeout: 10))
    XCTAssertTrue(app.staticTexts[translatedText].firstMatch.waitForExistence(timeout: 10))
    XCTAssertTrue(app.buttons["post-translation-copy"].firstMatch.exists)
    translate.tap()
    XCTAssertTrue(app.staticTexts[originalText].firstMatch.waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["post-translation-copy"].firstMatch.waitForNonExistence(timeout: 5))

    // Start with a known, different value copied by the app itself.
    openSharingMenu()
    let copyOriginal = app.buttons["Copy Text"].firstMatch
    XCTAssertTrue(copyOriginal.waitForExistence(timeout: 5))
    copyOriginal.tap()

    translate.tap()
    XCTAssertTrue(app.staticTexts[translatedText].firstMatch.waitForExistence(timeout: 10))
    let copyTranslation = app.buttons["post-translation-copy"].firstMatch
    XCTAssertTrue(copyTranslation.waitForExistence(timeout: 5))
    XCTAssertGreaterThanOrEqual(copyTranslation.frame.height, 44)
    copyTranslation.tap()
    assertReplyPastes(translatedText)

    openSharingMenu()
    XCTAssertTrue(copyOriginal.waitForExistence(timeout: 5))
    copyOriginal.tap()
    assertReplyPastes(originalText)

    openSharingMenu()
    // The system submenu exposes its title but can omit its accessibility identifier.
    let menuTranslation = app.buttons.matching(
      NSPredicate(
        format: "label == %@ AND identifier != %@", "Copy translation", "post-translation-copy")
    ).firstMatch
    XCTAssertTrue(menuTranslation.waitForExistence(timeout: 5))
    menuTranslation.tap()
    assertReplyPastes(translatedText)

    // Returning to original hides Copy translation.
    translate.tap()
    XCTAssertTrue(app.staticTexts[originalText].firstMatch.waitForExistence(timeout: 5))
    XCTAssertTrue(copyTranslation.waitForNonExistence(timeout: 5))
  }

  /// Long quoted posts expand and collapse in place independently of the outer post body while
  /// keeping card navigation to the quoted post intact (UI-04).
  @MainActor
  func testLongQuoteExpandsIndependentlyOfBodyAndOpensQuotedPost() {
    let app = syntheticReader()
    launchSyntheticPost("800063", app: app)
    let quoteExpand = app.buttons["quote-expand"].firstMatch
    XCTAssertTrue(quoteExpand.waitForExistence(timeout: 10))
    XCTAssertGreaterThanOrEqual(quoteExpand.frame.height, 44)
    XCTAssertEqual(quoteExpand.label, "Show more")

    quoteExpand.tap()
    XCTAssertTrue(wait(quoteExpand, "label == %@", "Show less"))
    quoteExpand.tap()
    XCTAssertTrue(wait(quoteExpand, "label == %@", "Show more"))

    let quoteCard = app.descendants(matching: .any)["view-quoted-post"].firstMatch
    XCTAssertTrue(quoteCard.exists)
    quoteCard.tap()
    XCTAssertTrue(
      app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", welcome)).firstMatch
        .waitForExistence(timeout: 10))
  }

  /// Reading mid-article keeps the current paragraph across in-article text size changes,
  /// orientation changes, and navigating into an embedded post and back (UI-05).
  @MainActor
  func testLongArticleKeepsParagraphAcrossTextSizeRotationAndEmbeddedPostReturn() {
    let app = syntheticReader()
    defer { XCUIDevice.shared.orientation = .portrait }
    launchSyntheticPost("800062", app: app)

    let page = timelinePage(app)
    XCTAssertTrue(page.waitForExistence(timeout: 10))
    let embedded = app.buttons["article-embedded-post-800001"].firstMatch
    for _ in 0..<8 where !embedded.isHittable { page.swipeUp() }
    XCTAssertTrue(embedded.waitForExistence(timeout: 5))
    let paragraph = app.staticTexts.matching(
      NSPredicate(format: "label BEGINSWITH %@", "Section paragraph 12.")
    ).firstMatch
    XCTAssertTrue(paragraph.waitForExistence(timeout: 5))
    // Bring paragraph 12 into the upper half of the viewport so cell recycling keeps it as the
    // anchored paragraph across text-size increases and landscape rotation.
    if paragraph.frame.minY > page.frame.midY {
      let start = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65))
      let end = page.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
      start.press(forDuration: 0.05, thenDragTo: end)
      XCTAssertTrue(paragraph.waitForExistence(timeout: 5))
    }

    let textSizeMenu = app.buttons["article-text-size"].firstMatch
    XCTAssertTrue(textSizeMenu.waitForExistence(timeout: 5))
    textSizeMenu.tap()
    let largestOption = app.buttons["Largest"].firstMatch
    XCTAssertTrue(largestOption.waitForExistence(timeout: 5))
    largestOption.tap()
    XCTAssertTrue(paragraph.waitForExistence(timeout: 5))

    XCUIDevice.shared.orientation = .landscapeLeft
    XCTAssertTrue(waitForCondition(timeout: 5) { app.frame.width > app.frame.height })
    XCTAssertTrue(paragraph.waitForExistence(timeout: 5))
    XCUIDevice.shared.orientation = .portrait
    XCTAssertTrue(waitForCondition(timeout: 5) { app.frame.height > app.frame.width })
    XCTAssertTrue(paragraph.waitForExistence(timeout: 5))

    if !embedded.isHittable { page.swipeUp() }
    if embedded.isHittable {
      embedded.tap()
      XCTAssertTrue(
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", welcome)).firstMatch
          .waitForExistence(timeout: 10))
      app.navigationBars.buttons.firstMatch.tap()
      XCTAssertTrue(paragraph.waitForExistence(timeout: 10))
    }
  }
}
