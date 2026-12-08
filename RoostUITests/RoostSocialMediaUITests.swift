import Foundation
import UIKit
import XCTest

final class RoostSocialMediaUITests: RoostUITestCase {
  @MainActor
  private func addFilter(
    _ text: String, pattern: Bool = false, collapse: Bool = false, app: XCUIApplication
  ) {
    let field = app.textFields["filter-text"]
    if !field.exists { app.buttons["open-add-filter"].tap() }
    XCTAssertTrue(field.waitForExistence(timeout: 5))
    app.buttons[pattern ? "Pattern" : "Words"].firstMatch.tap()
    if collapse {
      // A form picker opens as a menu.
      app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "When matched")).firstMatch
        .tap()
      let option = app.buttons["Collapse with a notice"].firstMatch
      XCTAssertTrue(option.waitForExistence(timeout: 5))
      option.tap()
    }
    field.tap()
    field.typeText(text)
    XCTAssertLessThan(titleHeight("Add Filter", app: app), 30)
    XCTAssertTrue(app.navigationBars.buttons["add-filter"].exists)
    app.buttons["add-filter"].tap()
  }

  /// Another account's profile offers Follow; X (a synthetic stand-in) confirms it and the
  /// profile shows Following; unfollowing asks first. The account's own profile has no button.
  /// A community's page starts with the community itself, with its sections under the header.
  @MainActor
  func testSyntheticCommunityPageShowsItsHeader() {
    let app = syntheticReader()
    openHomeMenuItem("open-communities", title: "Communities", app: app)
    XCTAssertTrue(app.staticTexts["Synthetic Community"].waitForExistence(timeout: 5))
    app.staticTexts["Synthetic Community"].tap()
    XCTAssertTrue(app.navigationBars["Community"].waitForExistence(timeout: 5))
    let header = app.descendants(matching: .any)["community-header"].firstMatch
    XCTAssertTrue(header.waitForExistence(timeout: 10))
    XCTAssertTrue(header.staticTexts["Synthetic Community"].exists)
    XCTAssertTrue(header.staticTexts["A local test community."].exists)
    XCTAssertTrue(header.buttons["community-members-link"].label.contains("1.2K"))
    XCTAssertTrue(waitFor(app.buttons["community-membership"], label: "Joined"))
    let rules = app.descendants(matching: .any)["community-rules"].firstMatch
    XCTAssertTrue(rules.exists)
    rules.tap()
    XCTAssertTrue(app.staticTexts["1. Be kind"].waitForExistence(timeout: 5))
    XCTAssertTrue(header.buttons["community-compose"].isHittable)
    XCTAssertGreaterThanOrEqual(header.buttons["community-compose"].frame.height, 44)
    XCTAssertFalse(header.buttons["community-more-actions"].exists)
    XCTAssertEqual(app.buttons.matching(identifier: "community-more-actions").count, 1)
    app.buttons["community-more-actions"].tap()
    XCTAssertTrue(app.buttons["community-search-open"].exists)
    XCTAssertTrue(app.buttons["unpin-community"].exists)
    app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)).tap()
    keep(app, "Community page header")
    let sections = app.segmentedControls["community-sections"].firstMatch
    XCTAssertTrue(sections.exists)
    XCTAssertGreaterThanOrEqual(sections.frame.minY, header.frame.maxY - 1)
    let top = sections.buttons["Top"]
    top.tap()
    XCTAssertTrue(
      app.descendants(matching: .any)["community-header"].firstMatch.waitForExistence(timeout: 10))
  }

  @MainActor
  func testSyntheticFiltersHideCollapseAndRefuseEmptyMatches() {
    let app = syntheticReader()
    let third = "A third synthetic post for keyboard reading."
    XCTAssertTrue(app.staticTexts[third].waitForExistence(timeout: 5))
    openAccounts(app)
    openFilteringSettings(app)
    let filters = app.buttons["open-filters"]
    for _ in 0..<5 where !filters.isHittable { app.swipeUp() }
    filters.tap()
    XCTAssertTrue(app.navigationBars["Local filters"].waitForExistence(timeout: 5))
    // The two editors keep separate drafts. Only Save normalizes and installs a list.
    app.buttons["open-feed-keywords"].tap()
    let feedEditor = app.textViews["keyword-editor-feed"]
    XCTAssertTrue(feedEditor.waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["save-keywords-feed"].isEnabled)
    feedEditor.tap()
    feedEditor.typeText("  unmatched feed keyword  \n\nunmatched feed keyword\n")
    XCTAssertTrue(app.buttons["save-keywords-feed"].isEnabled)
    app.buttons["save-keywords-feed"].tap()
    let normalizedFeed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "value == %@", "unmatched feed keyword"), object: feedEditor)
    XCTAssertEqual(XCTWaiter.wait(for: [normalizedFeed], timeout: 5), .completed)
    XCTAssertFalse(app.buttons["save-keywords-feed"].isEnabled)
    app.navigationBars["Feed Keywords"].buttons.firstMatch.tap()
    app.buttons["open-reply-keywords"].tap()
    let replyEditor = app.textViews["keyword-editor-replies"]
    XCTAssertTrue(replyEditor.waitForExistence(timeout: 5))
    XCTAssertEqual(replyEditor.value as? String, "")
    XCTAssertFalse(app.buttons["save-keywords-replies"].isEnabled)
    replyEditor.tap()
    replyEditor.typeText("third synthetic\n")
    app.buttons["save-keywords-replies"].tap()
    let savedReplies = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "value == %@", "third synthetic"), object: replyEditor)
    XCTAssertEqual(XCTWaiter.wait(for: [savedReplies], timeout: 5), .completed)
    XCTAssertFalse(app.buttons["save-keywords-replies"].isEnabled)
    app.navigationBars["Reply Keywords"].buttons.firstMatch.tap()
    // A pattern that matches empty text is refused with its reason and nothing is saved.
    addFilter(".*", pattern: true, app: app)
    XCTAssertTrue(
      app.descendants(matching: .any)["filter-rejection"].firstMatch.waitForExistence(timeout: 5))
    XCTAssertTrue(app.navigationBars["Add Filter"].exists)
    keep(app, "Refused filter with its reason")
    app.textFields["filter-text"].tap()
    app.textFields["filter-text"].typeText(
      XCUIKeyboardKey.delete.rawValue + XCUIKeyboardKey.delete.rawValue)
    // Editing the refused text drops its reason.
    let reason = app.descendants(matching: .any)["filter-rejection"].firstMatch
    let dropped = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: reason)
    XCTAssertEqual(XCTWaiter.wait(for: [dropped], timeout: 5), .completed)
    addFilter("third synthetic", app: app)
    XCTAssertTrue(app.staticTexts["third synthetic"].waitForExistence(timeout: 5))
    // The keyboard goes away so the new filter can be seen in the list.
    let closed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: app.keyboards.firstMatch)
    XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 5), .completed)
    addFilter("Quoting", collapse: true, app: app)
    XCTAssertTrue(app.staticTexts["Quoting"].waitForExistence(timeout: 5))
    keep(app, "Saved filters")
    app.navigationBars["Local filters"].buttons.firstMatch.tap()
    closeAccounts(app)
    // Hidden without another request; the collapsed post can still be shown on this page.
    let gone = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: app.staticTexts[third])
    XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 5), .completed)
    let notice = app.descendants(matching: .any)["filtered-post"].firstMatch
    XCTAssertTrue(notice.waitForExistence(timeout: 5))
    XCTAssertFalse(app.staticTexts["Quoting a synthetic post."].exists)
    keep(app, "Filtered home")
    app.buttons["show-filtered-post"].firstMatch.tap()
    XCTAssertTrue(app.staticTexts["Quoting a synthetic post."].waitForExistence(timeout: 5))
  }

  @MainActor
  func testSyntheticRuleListIsPinnedVerifiedAndApplied() {
    let app = syntheticReader()
    let third = "A third synthetic post for keyboard reading."
    XCTAssertTrue(app.staticTexts[third].waitForExistence(timeout: 5))
    openAccounts(app)
    openFilteringSettings(app)
    let filters = app.buttons["open-filters"]
    for _ in 0..<5 where !filters.isHittable { app.swipeUp() }
    filters.tap()
    XCTAssertTrue(app.navigationBars["Local filters"].waitForExistence(timeout: 5))
    let open = app.buttons["open-add-rule-list"]
    for _ in 0..<3 where !open.isHittable { app.swipeUp() }
    open.tap()
    XCTAssertTrue(app.navigationBars["Add Rule List"].waitForExistence(timeout: 5))
    // A pasted link fills in the fields; the built-in repository answers on the device.
    let link = app.textFields["rule-list-link"]
    link.tap()
    link.typeText("https://github.com/roost-synthetic/rules/blob/main/muted.txt")
    XCTAssertEqual(app.textFields["rule-list-owner"].value as? String, "roost-synthetic")
    XCTAssertEqual(app.textFields["rule-list-path"].value as? String, "muted.txt")
    keep(app, "Rule list from a link")
    let add = app.buttons["add-rule-list"]
    for _ in 0..<3 where !add.isHittable { app.swipeUp() }
    add.tap()
    XCTAssertTrue(app.navigationBars["Local filters"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["roost-synthetic/rules"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["Rules: 1 · Commit 5f1d0c3"].exists)
    // The branch still points to the same commit, so the check downloads nothing new.
    app.buttons["update-rule-list"].tap()
    XCTAssertTrue(app.staticTexts["Already up to date."].waitForExistence(timeout: 5))
    keep(app, "Rule list in use")
    app.navigationBars["Local filters"].buttons.firstMatch.tap()
    closeAccounts(app)
    let gone = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: app.staticTexts[third])
    XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 5), .completed)
  }

  /// Notification rows share a post row's grid: the avatar fills the gutter at the 20 pt page
  /// inset, the title starts on the avatar's first line where a post's text starts, and the
  /// unread dot is centred in the page inset beside the avatar.
  @MainActor
  func testNotificationRowsSharePostRowGrid() {
    let app = syntheticReader()
    defer { app.terminate() }
    let postAuthor = app.buttons.matching(identifier: "post-author").firstMatch
    XCTAssertTrue(postAuthor.waitForExistence(timeout: 10))
    let textLeading = postAuthor.frame.minX
    let pageLeading = app.windows.firstMatch.frame.minX
    openTab("Notifications", app: app)
    let target = app.buttons.matching(identifier: "notification-target").firstMatch
    XCTAssertTrue(target.waitForExistence(timeout: 10))
    let author = app.buttons.matching(identifier: "notification-author").firstMatch
    XCTAssertTrue(author.exists)
    XCTAssertEqual(target.frame.minX, textLeading, accuracy: 0.5)
    XCTAssertEqual(
      app.links["notification-external-link"].firstMatch.frame.minX, textLeading, accuracy: 0.5)
    // The 40 pt avatar is centred in its 44 pt link.
    XCTAssertEqual(author.frame.midX - 20, pageLeading + 20, accuracy: 0.5)
    // AX frames are converted between coordinate spaces and can differ by a few ULPs.
    XCTAssertGreaterThanOrEqual(author.frame.height, 44 - 0.000001)
    XCTAssertEqual(target.frame.minY, author.frame.midY - 20, accuracy: 1)
    let dot = app.descendants(matching: .any)["notification-unread"].firstMatch
    XCTAssertTrue(dot.exists)
    XCTAssertEqual(dot.frame.midX, pageLeading + 10, accuracy: 0.5)
    XCTAssertEqual(dot.label, "New")
  }

  @MainActor
  func testNotificationBadgesClearOnlyTheViewedTab() {
    let app = syntheticReader(["--roost-synthetic-search-lists-notification-badges"])
    defer { app.terminate() }
    openTab("Notifications", app: app)
    let tabs = app.segmentedControls["notification-tabs"]
    XCTAssertTrue(tabs.waitForExistence(timeout: 5))
    let all = tabs.buttons.element(boundBy: 0)
    let mentions = tabs.buttons.element(boundBy: 1)
    XCTAssertTrue(waitFor(all, label: "All •", timeout: 5))
    mentions.tap()
    XCTAssertTrue(
      app.descendants(matching: .any)["timeline-notification"].firstMatch.waitForExistence(
        timeout: 5))
    XCTAssertTrue(waitFor(mentions, label: "Mentions •", timeout: 5))
    for _ in 0..<12 { app.scrollViews["timeline-page"].firstMatch.swipeUp() }
    XCTAssertTrue(waitFor(mentions, label: "Mentions", timeout: 5))
    XCTAssertEqual(all.label, "All •")
    all.tap()
    XCTAssertEqual(all.label, "All •")
    for _ in 0..<12 { app.scrollViews["timeline-page"].firstMatch.swipeUp() }
    XCTAssertTrue(waitFor(all, label: "All", timeout: 5))
    XCTAssertEqual(mentions.label, "Mentions")
  }

  /// Both Notifications segments (All and Mentions) populate and refresh cleanly at regular and
  /// accessibility text sizes without the navigation bar or category control covering the first row.
  @MainActor
  func testNotificationsBothSegmentsRefreshWithoutTopBarOverlapAtRegularAndAccessibilitySizes() {
    for accessibility in [false, true] {
      let args =
        accessibility
        ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        : []
      let app = syntheticReader(args)
      defer { app.terminate() }
      openTab("Notifications", app: app)

      let navBar = app.navigationBars["Notifications"].firstMatch
      XCTAssertTrue(navBar.waitForExistence(timeout: 10))
      let firstRow = app.descendants(matching: .any)["timeline-notification"].firstMatch
      XCTAssertTrue(firstRow.waitForExistence(timeout: 10))

      func topChromeMaxY() -> CGFloat {
        let tabs: XCUIElement =
          accessibility
          ? app.buttons["notification-tabs"].firstMatch
          : app.segmentedControls["notification-tabs"].firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 5))
        return max(navBar.frame.maxY, tabs.frame.maxY)
      }

      func assertFirstRowClearOfTopChrome() {
        let topLimit = topChromeMaxY()
        XCTAssertTrue(
          waitForCondition(timeout: 10) {
            firstRow.exists && firstRow.frame.minY >= topLimit - 1
          },
          "First notification (\(firstRow.frame.minY)) overlapped top chrome (\(topLimit))")
      }

      // Refresh All segment with data.
      assertFirstRowClearOfTopChrome()
      refresh(app)
      assertFirstRowClearOfTopChrome()

      // Switch to Mentions segment and refresh with data.
      if accessibility {
        let menu = app.buttons["notification-tabs"].firstMatch
        menu.tap()
        let mentionsChoice = app.buttons["Mentions"].firstMatch
        XCTAssertTrue(mentionsChoice.waitForExistence(timeout: 5))
        mentionsChoice.tap()
      } else {
        let tabs = app.segmentedControls["notification-tabs"].firstMatch
        tabs.buttons.element(boundBy: 1).tap()
      }
      XCTAssertTrue(firstRow.waitForExistence(timeout: 10))
      assertFirstRowClearOfTopChrome()
      refresh(app)
      assertFirstRowClearOfTopChrome()
      keep(
        app,
        accessibility
          ? "Notifications refreshed at accessibility size"
          : "Notifications refreshed at regular size")
    }
  }

  /// Failed thumbnails remain gallery buttons at the largest text size, including after
  /// rotation. Failed images expose a local retry and can still open the gallery.
  @MainActor
  func testSyntheticMediaAtLargestSizeOpenAndReturnAcrossRotation() throws {
    XCUIDevice.shared.orientation = .portrait
    defer { XCUIDevice.shared.orientation = .portrait }
    let app = syntheticReader([
      "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
      "--roost-scroll-restore-evidence",
    ])
    app.open(try XCTUnwrap(URL(string: "roost://post?id=800004")))
    func openAndReturn(_ description: String) {
      let tile = app.buttons.matching(
        NSPredicate(format: "label CONTAINS %@", description)
      ).firstMatch
      XCTAssertTrue(tile.waitForExistence(timeout: 10))
      let page = app.scrollViews["timeline-page"].firstMatch
      let navigation = app.navigationBars["Post"]
      let tabBar = app.tabBars.firstMatch
      XCTAssertTrue(tabBar.waitForExistence(timeout: 5))
      let homeTab = tabBar.buttons["Home"]
      XCTAssertTrue(navigation.exists)
      XCTAssertTrue(homeTab.waitForExistence(timeout: 5))
      XCTAssertTrue(homeTab.isSelected)
      // AX can mark a clipped tile hittable while its tap centre is behind navigation chrome.
      // Rotation changes the viewport; use its current bounds before opening the same tile.
      func visibleTapCentre() -> Bool {
        tile.isHittable && tile.frame.midY > navigation.frame.maxY
          && tile.frame.midY < tabBar.frame.minY
      }
      for _ in 0..<10 {
        if visibleTapCentre() { break }
        let top = navigation.frame.maxY
        let bottom = tabBar.frame.minY
        guard bottom > top else {
          XCTFail("The current content viewport must have a positive height")
          return
        }
        let middle = (top + bottom) / 2
        let displacement = middle - tile.frame.midY
        // Short measured drags avoid oscillating past a tall tile in landscape.
        let distance = min(abs(displacement), (bottom - top) * 0.6)
        let direction: CGFloat = displacement > 0 ? 1 : -1
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let x = page.frame.midX - app.frame.minX
        let start = origin.withOffset(
          CGVector(dx: x, dy: middle - direction * distance / 2 - app.frame.minY))
        let end = origin.withOffset(
          CGVector(dx: x, dy: middle + direction * distance / 2 - app.frame.minY))
        start.press(forDuration: 0.05, thenDragTo: end)
      }
      XCTAssertTrue(tile.isHittable)
      guard visibleTapCentre() else {
        XCTFail("The media tap centre must be inside the current content viewport")
        return
      }
      if app.frame.width < app.frame.height {
        XCTAssertGreaterThan(tile.frame.width, app.frame.width * 0.75)
      }
      let before = tile.frame.minY
      tile.tap()
      XCTAssertTrue(app.buttons["media-save"].waitForExistence(timeout: 10))
      if description == "Synthetic photo" {
        let surface = app.descendants(matching: .any)["gallery-photo"].firstMatch
        XCTAssertTrue(surface.waitForExistence(timeout: 10))
        XCTAssertTrue(surface.buttons["retry-image"].waitForExistence(timeout: 15))
        surface.doubleTap()
        XCTAssertFalse(app.buttons["gallery-reset-zoom"].exists)
        XCTAssertTrue(surface.buttons["retry-image"].isHittable)
      }
      app.buttons["Close"].tap()
      XCTAssertTrue(app.buttons["media-save"].waitForNonExistence(timeout: 5))
      let restored = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in
          MainActor.assumeIsolated { tile.isHittable && abs(tile.frame.minY - before) <= 35 }
        }, object: nil)
      XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 10), .completed)
      XCTAssertEqual(tile.frame.minY, before, accuracy: 35)
    }
    for description in ["Synthetic photo", "Synthetic GIF", "Synthetic video"] {
      openAndReturn(description)
    }
    XCUIDevice.shared.orientation = .landscapeLeft
    XCTAssertGreaterThan(app.frame.width, app.frame.height)
    openAndReturn("Synthetic photo")
    XCUIDevice.shared.orientation = .portrait
    XCTAssertLessThan(app.frame.width, app.frame.height)
    openAndReturn("Synthetic photo")
    keep(app, "Largest media controls remain reachable after rotating back to portrait")
    app.terminate()
    app.launchArguments += ["--roost-synthetic-media-collection"]
    app.launch()
    app.open(try XCTUnwrap(URL(string: "https://x.com/i/status/800050/photo/1")))
    XCTAssertTrue(app.buttons["media-save"].waitForExistence(timeout: 10))
    let image = app.descendants(matching: .any)["gallery-photo"].firstMatch
    XCTAssertTrue(image.waitForExistence(timeout: 10))
    let loading = app.progressIndicators.firstMatch
    XCTAssertTrue(loading.waitForNonExistence(timeout: 10))
    image.doubleTap()
    let reset = app.buttons["gallery-reset-zoom"]
    XCTAssertTrue(reset.waitForExistence(timeout: 10))
    XCTAssertTrue(reset.isHittable)
    XCTAssertGreaterThanOrEqual(reset.frame.width, 44)
    XCTAssertGreaterThanOrEqual(reset.frame.height, 44)
    reset.tap()
    XCTAssertTrue(reset.waitForNonExistence(timeout: 5))
    XCUIDevice.shared.orientation = .landscapeLeft
    XCTAssertTrue(loading.waitForNonExistence(timeout: 10))
    image.doubleTap()
    XCTAssertTrue(reset.waitForExistence(timeout: 10))
    XCTAssertTrue(reset.isHittable)
    XCTAssertGreaterThanOrEqual(reset.frame.height, 44)
    reset.tap()
    XCTAssertTrue(reset.waitForNonExistence(timeout: 5))
    keep(app, "Loaded image zoom resets at largest text after rotation")
    app.buttons["Close"].tap()
  }
}
