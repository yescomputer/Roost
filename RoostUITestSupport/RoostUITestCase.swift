import Foundation
import UIKit
import XCTest

/// UI navigation only; no real-login flags, credentials or live test methods.
class RoostUITestCase: XCTestCase {
  @MainActor var accountReturnTab = "Home"
  @MainActor var accountReturnID: String?

  override func tearDown() async throws {
    await MainActor.run {
      let app = XCUIApplication()
      if app.state == .runningForeground, app.frame.width > app.frame.height {
        XCUIDevice.shared.orientation = .portrait
        let portrait = XCTNSPredicateExpectation(
          predicate: NSPredicate { _, _ in app.frame.height > app.frame.width }, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [portrait], timeout: 10), .completed)
      }
    }
    try await super.tearDown()
  }

  @MainActor
  func openAccounts(_ app: XCUIApplication) {
    let add = app.buttons["add-account"]
    if add.exists || app.buttons["add-account-empty"].exists { return }
    accountReturnTab =
      app.tabBars.buttons.allElementsBoundByIndex.first { $0.isSelected }?.label ?? "Home"
    openAccountDrawer(app)
    let manage = app.buttons["manage-accounts"].firstMatch
    XCTAssertTrue(manage.waitForExistence(timeout: 5))
    manage.tap()
    XCTAssertTrue(add.waitForExistence(timeout: 5))
    let selected = app.buttons.matching(
      NSPredicate(format: "identifier BEGINSWITH %@ AND selected == true", "select-account-")
    ).firstMatch
    // A large-font account row can fill the sheet. Reveal the selected row before reading it.
    let list = app.collectionViews["accounts-list"]
    XCTAssertTrue(list.waitForExistence(timeout: 5))
    for _ in 0..<8 where !selected.exists { list.swipeUp() }
    accountReturnID = selected.exists ? selected.identifier : nil
    XCTAssertNotNil(accountReturnID, "The account panel must identify its selected account")
  }

  @MainActor
  func closeAccounts(_ app: XCUIApplication) {
    let selected = app.buttons.matching(
      NSPredicate(
        format: "identifier BEGINSWITH %@ AND selected == true", "select-account-")
    ).firstMatch
    let sameAccount = !selected.exists || selected.identifier == accountReturnID
    if app.buttons["accounts-done"].exists { app.buttons["accounts-done"].tap() }
    if app.tabBars.firstMatch.exists { openTab(sameAccount ? accountReturnTab : "Home", app: app) }
  }

  /// Settings open from the account drawer's Settings row, pushed on the current tab.
  @MainActor
  func openSettings(_ app: XCUIApplication) {
    if app.buttons["accounts-done"].exists { app.buttons["accounts-done"].tap() }
    if app.collectionViews["settings-page"].isHittable { return }
    openAccountDrawer(app)
    let row = app.buttons["me-settings"]
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    row.tap()
    XCTAssertTrue(app.collectionViews["settings-page"].waitForExistence(timeout: 5))
  }

  /// SwiftUI exposes both a labelled row and its native switch. Tap the switch, not the row gap.
  @MainActor
  func tapSwitch(_ control: XCUIElement) {
    XCTAssertTrue(control.waitForExistence(timeout: 5))
    XCTAssertTrue(control.isEnabled)
    let native = control.switches.firstMatch
    // XCTest scrolls the actual switch into view when resolving its tap. The SwiftUI row's
    // independent isHittable flag is not the state change being tested; callers check that change.
    if native.exists { native.tap() } else { control.tap() }
  }

  /// Opens the editor's Drafts menu, which saves here, moves to X and switches drafts.
  @MainActor
  func openComposerDraftMenu(_ app: XCUIApplication) {
    let menu = app.buttons["composer-drafts"]
    XCTAssertTrue(menu.waitForExistence(timeout: 5))
    menu.tap()
  }

  /// Saves the open editor's draft on this device from its Drafts menu.
  @MainActor
  func saveComposerDraft(_ app: XCUIApplication) {
    openComposerDraftMenu(app)
    let save = app.buttons["composer-save"]
    XCTAssertTrue(save.waitForExistence(timeout: 5))
    save.tap()
  }

  /// Whether the Drafts menu can save the draft here; the menu is closed again.
  @MainActor
  func composerCanSaveDraft(_ app: XCUIApplication) -> Bool {
    openComposerDraftMenu(app)
    let save = app.buttons["composer-save"]
    XCTAssertTrue(save.waitForExistence(timeout: 5))
    let enabled = save.isEnabled
    app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap()
    XCTAssertTrue(save.waitForNonExistence(timeout: 5))
    return enabled
  }

  /// Opens the picker that switches the editor to another draft.
  @MainActor
  func openComposerDraftPicker(_ app: XCUIApplication) {
    openComposerDraftMenu(app)
    let open = app.buttons["composer-open-drafts"]
    XCTAssertTrue(open.waitForExistence(timeout: 5))
    open.tap()
  }

  /// Unfolds the editor's post options when they are folded.
  @MainActor
  func showComposerOptions(_ app: XCUIApplication) {
    let choice = app.switches["composer-disclosure-ai"]
    guard !choice.exists else { return }
    let row = app.buttons["composer-options"]
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    row.tap()
    XCTAssertTrue(choice.waitForExistence(timeout: 5))
  }

  /// Rows on Filters and muting rather than on Settings itself.
  static let filteringRows: Set<String> = [
    "open-filters", "account-hidden-topics", "open-x-muted-words", "open-muted-accounts",
    "open-blocked-accounts", "open-x-notification-filters",
  ]

  /// Opens Filters and muting from Settings.
  @MainActor
  func openFilteringSettings(_ app: XCUIApplication) {
    openSettings(app)
    let row = app.buttons["open-filtering"]
    for _ in 0..<5 where !row.isHittable { app.swipeUp() }
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    row.tap()
    XCTAssertTrue(app.collectionViews["filtering-settings"].waitForExistence(timeout: 5))
  }

  /// Opens one settings page from its row and waits for its title.
  @MainActor
  func openSetting(_ row: String, title: String, app: XCUIApplication) {
    if Self.filteringRows.contains(row) { openFilteringSettings(app) } else { openSettings(app) }
    let button = app.buttons[row]
    for _ in 0..<5 where !button.isHittable { app.swipeUp() }
    XCTAssertTrue(button.waitForExistence(timeout: 5), row)
    button.tap()
    XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 5), title)
  }

  /// Use each feature's canonical entry after the UX consolidation.
  @MainActor
  func openHomeMenuItem(_ identifier: String, title: String, app: XCUIApplication) {
    if identifier == "open-drafts", app.buttons["drafts-done"].isHittable { return }
    if app.buttons["manage-timelines-done"].exists { app.buttons["manage-timelines-done"].tap() }
    switch identifier {
    case "home-hidden-topics":
      openTab("Home", app: app)
      revealHomeFeed("home-feed-ranked", app: app)
      app.buttons["home-feed-ranked"].tap()
      // For You's title menu holds what the timeline hides; menu items carry no identifier.
      app.navigationBars["Home"].buttons["Home"].tap()
      let topics = app.buttons["Hidden topics"]
      XCTAssertTrue(topics.waitForExistence(timeout: 5))
      topics.tap()
    case "open-pinned-order":
      openTab("Home", app: app)
      app.buttons["home-manage-timelines"].tap()
      let edit = app.buttons["manage-timelines-edit"]
      XCTAssertTrue(edit.waitForExistence(timeout: 5))
      edit.tap()
    default:
      openAccountDrawer(app)
      let ids = [
        "open-drafts": "me-drafts", "open-lists": "me-lists", "open-communities": "me-communities",
      ]
      let item = app.buttons[ids[identifier] ?? identifier]
      for _ in 0..<8 where !item.isHittable { app.buttons["me-profile"].swipeUp() }
      XCTAssertTrue(item.waitForExistence(timeout: 5), title)
      XCTAssertTrue(item.isHittable)
      item.tap()
    }
  }

  /// Opens the account drawer from the shown tab's root. Tabs preserve navigation stacks, so
  /// pages pushed on the tab go back through native Back buttons first.
  @MainActor
  func openAccountDrawer(_ app: XCUIApplication) {
    if app.buttons["drafts-done"].isHittable { app.buttons["drafts-done"].tap() }
    let root = app.buttons["me-profile"]
    if root.isHittable { return }
    let open = app.buttons["toolbar-open-me"].firstMatch
    for _ in 0..<8 where !open.isHittable {
      guard
        let back = app.navigationBars.buttons.matching(identifier: "BackButton")
          .allElementsBoundByIndex.first(where: \.isHittable)
      else { break }
      back.tap()
    }
    if !open.isHittable { revealBars(app) }
    XCTAssertTrue(
      open.waitForExistence(timeout: 5), "A tab root's account picture opens the drawer")
    open.tap()
    XCTAssertTrue(root.waitForExistence(timeout: 5), "The drawer must be open before its actions")
  }

  /// Closes the account drawer, if open, by tapping the dimmed tabs beside it.
  @MainActor
  func closeAccountDrawer(_ app: XCUIApplication) {
    let drawer = app.buttons["drawer-avatar"]
    guard drawer.exists else { return }
    app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
    XCTAssertTrue(drawer.waitForNonExistence(timeout: 5))
  }

  @MainActor
  func openTab(_ title: String, app: XCUIApplication) {
    if app.buttons["drafts-done"].isHittable { app.buttons["drafts-done"].tap() }
    closeAccountDrawer(app)
    revealTab(title, app: app).tap()
  }

  /// All iOS timeline pages use a `UICollectionView` exposing `"timeline-page"`.
  @MainActor
  func timelinePage(_ app: XCUIApplication) -> XCUIElement {
    let collection = app.collectionViews["timeline-page"].firstMatch
    if collection.exists { return collection }
    let scroll = app.scrollViews["timeline-page"].firstMatch
    if scroll.exists { return scroll }
    return app.descendants(matching: .any).matching(
      NSPredicate(
        format: "identifier == %@ AND (elementType == %d OR elementType == %d)",
        "timeline-page",
        XCUIElement.ElementType.collectionView.rawValue,
        XCUIElement.ElementType.scrollView.rawValue)
    ).firstMatch
  }

  /// Feed bars hide during reading. Reverse a short distance to bring them back.
  @MainActor
  func revealBars(_ app: XCUIApplication) {
    let feed = timelinePage(app)
    guard feed.exists else { return }
    feed.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)).press(
      forDuration: 0.1,
      thenDragTo: feed.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65)))
  }

  @MainActor
  @discardableResult
  func revealTab(_ title: String, app: XCUIApplication) -> XCUIElement {
    let translated = [
      "Home": "主页", "Search": "搜索", "Bookmarks": "书签", "Notifications": "通知",
    ]
    let label = app.launchArguments.contains("(zh-Hans)") ? (translated[title] ?? title) : title
    let tab = app.tabBars.buttons[label]
    if !tab.isHittable { revealBars(app) }
    XCTAssertTrue(tab.waitForExistence(timeout: 5))
    return tab
  }

  /// The account's own profile opens from the account drawer's Profile row.
  @MainActor
  func openOwnProfile(_ app: XCUIApplication) {
    openAccountDrawer(app)
    let account = app.buttons["me-profile"]
    XCTAssertTrue(account.waitForExistence(timeout: 10))
    account.tap()
    let profileTitle = app.launchArguments.contains("(zh-Hans)") ? "个人资料" : "Profile"
    XCTAssertTrue(app.navigationBars[profileTitle].waitForExistence(timeout: 10))
  }

  /// Post action names describe expected state; assertions use native selection and visible counts.
  /// Other controls use their default label and value.
  @MainActor
  func waitFor(
    _ element: XCUIElement, label: String, value: String? = nil, timeout: TimeInterval = 5
  ) -> Bool {
    if ["post-like", "post-repost", "post-bookmark"].contains(element.identifier) {
      let selected = ["unlike", "undo repost", "remove bookmark"].contains(label.lowercased())
      let count = value?.split(separator: " ").first.map(String.init)
      let predicate = NSPredicate { _, _ in
        element.isSelected == selected && (count == nil || (element.value as? String) == count)
      }
      return XCTWaiter.wait(
        for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout
      ) == .completed
    }
    let format = value == nil ? "label == %@" : "label == %@ AND value == %@"
    let arguments: [Any] = value.map { [label, $0] } ?? [label]
    let expectation = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: format, argumentArray: arguments), object: element)
    return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
  }

  @MainActor
  func pressMenuItem(_ identifier: String, title: String, bar: String, app: XCUIApplication) {
    let direct = app.buttons[identifier]
    if direct.exists {
      direct.tap()
      return
    }
    let overflow = app.navigationBars[bar].buttons["More"]
    XCTAssertTrue(overflow.waitForExistence(timeout: 5))
    overflow.tap()
    let item = app.buttons[title].firstMatch
    XCTAssertTrue(item.waitForExistence(timeout: 5))
    item.tap()
  }

  /// Expand only collapsed attachment controls, preserving UUIDs across reordering.
  @MainActor
  func expandComposerAttachments(_ app: XCUIApplication) {
    let toggles = app.buttons.matching(
      NSPredicate(format: "identifier BEGINSWITH %@", "composer-attachment-toggle-"))
    // A sheet can finish its tap animation before its draft has loaded. Enumerating now
    // would return zero controls and silently skip expansion on a cold or reopened draft.
    XCTAssertTrue(toggles.firstMatch.waitForExistence(timeout: 10))
    let ids = toggles.allElementsBoundByIndex.map(\.identifier)
    for id in ids {
      let toggle = app.buttons[id]
      guard !toggle.isSelected else { continue }
      // Native tap scrolls the editor's target into view; the first ScrollView may instead
      // belong to the timeline behind this sheet. The selected state verifies expansion.
      toggle.tap()
      XCTAssertTrue(waitForCondition { toggle.isSelected })
    }
  }

  /// The pinned account row and insertion bar are outside the scrollable editor. Restrict
  /// swipes to that viewport, including while a keyboard changes its size.
  @MainActor
  func revealComposerControl(_ control: XCUIElement, app: XCUIApplication) {
    let scroll = app.scrollViews["composer-scroll"]
    XCTAssertTrue(scroll.waitForExistence(timeout: 5))
    for attempt in 0..<16 {
      let top = max(scroll.frame.minY, app.buttons["composer-close"].frame.maxY)
      var bottom = app.frame.maxY - 12
      if app.keyboards.firstMatch.exists {
        bottom = min(bottom, app.keyboards.firstMatch.frame.minY)
      }
      let predictions = app.otherElements["Typing Predictions"].firstMatch
      if predictions.exists { bottom = min(bottom, predictions.frame.minY) }
      if control.exists, control.isHittable,
        control.frame.minY >= top, control.frame.maxY <= bottom
      {
        return
      }
      let tools = app.descendants(matching: .any)["composer-insert-tools"].firstMatch
      let scrollBottom = min(bottom, scroll.frame.maxY, tools.exists ? tools.frame.minY : bottom)
      let height = scrollBottom - top
      XCTAssertGreaterThan(height, 0)
      guard height > 0 else { return }
      let frame = control.exists ? control.frame : .zero
      let delta =
        frame.isEmpty
        ? (attempt < 8 ? -height : height)
        : frame.midY - (top + scrollBottom) / 2
      let down = delta < 0
      let distance = min(max(abs(delta), 44), height * 0.6)
      let startY = top + height * (down ? 0.2 : 0.8)
      let endY = startY + (down ? distance : -distance)
      // Full swipes can alternate above and below a small button forever. Move toward
      // the viewport center and stop momentum before lifting. The padding beside the
      // editor avoids starting a gesture on an image-preview button.
      let origin = app.coordinate(withNormalizedOffset: .zero)
      let x = scroll.frame.minX + 8 - app.frame.minX
      let start = origin.withOffset(CGVector(dx: x, dy: startY - app.frame.minY))
      let end = origin.withOffset(CGVector(dx: x, dy: endY - app.frame.minY))
      start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
      XCTAssertFalse(
        app.buttons["composer-poll-image-preview-done"].exists,
        "Scrolling the editor must not open a choice-photo preview")
    }
    let hierarchy = XCTAttachment(string: app.debugDescription)
    hierarchy.lifetime = .keepAlways
    add(hierarchy)
    XCTFail("Composer control outside viewport: \(control.identifier), \(control.frame)")
  }

  /// Confirmed publications remain as read-only activity, distinct from editable local drafts.
  @MainActor
  func assertPublishedDraftActivity(_ app: XCUIApplication) {
    let drafts = app.buttons.matching(
      NSPredicate(format: "identifier BEGINSWITH %@", "draft-open-"))
    XCTAssertEqual(drafts.count, 0)
    let page = app.collectionViews["local-drafts-list"]
    XCTAssertTrue(page.waitForExistence(timeout: 5))
    let posted = app.staticTexts["Posted"].firstMatch
    for _ in 0..<10 where !posted.exists { page.swipeUp() }
    XCTAssertTrue(posted.waitForExistence(timeout: 5))
    XCTAssertEqual(drafts.count, 0)
  }

  func waitForCondition(timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) -> Bool {
    let expectation = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in condition() }, object: nil)
    return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
  }

  @MainActor
  func advanceCalendarAndAssertStable(_ picker: XCUIElement, app: XCUIApplication) -> XCUIElement {
    let dateButton = picker.buttons.element(boundBy: 1)
    for _ in 0..<5 where !dateButton.isHittable { app.swipeUp() }
    dateButton.tap()
    let calendar = app.datePickers.matching(
      NSPredicate(format: "identifier != %@", picker.identifier)
    ).firstMatch
    XCTAssertTrue(calendar.waitForExistence(timeout: 5))
    func labels() -> [String] {
      calendar.buttons.allElementsBoundByIndex.map(\.label)
        + calendar.staticTexts.allElementsBoundByIndex.map(\.label)
    }
    let previous = labels()
    XCTAssertFalse(previous.isEmpty)
    app.buttons["DatePicker.NextMonth"].tap()
    XCTAssertTrue(waitForCondition { labels() != previous })
    let next = labels()
    assertRemains({ calendar.exists && labels() == next }, for: 5)
    return calendar
  }

  /// A negative observation window: fail if the state changes at any observed point.
  func assertRemains(_ condition: @escaping () -> Bool, for duration: TimeInterval) {
    let changed = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in !condition() }, object: nil)
    changed.isInverted = true
    XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: duration), .completed)
  }

  func waitFor(
    _ count: @autoclosure @escaping () -> Int, equals expected: Int, timeout: TimeInterval
  )
    -> Bool
  {
    waitForCondition(timeout: timeout) { count() == expected }
  }

  /// Asks the visible live page for a refresh with its keyboard shortcut, once.
  @MainActor
  func refresh(_ app: XCUIApplication) {
    app.typeKey("r", modifierFlags: .command)
  }
  @MainActor
  func revealHomeFeed(_ id: String, app: XCUIApplication) {
    let item = app.buttons[id]
    let strip = app.scrollViews.containing(.button, identifier: id).firstMatch
    let viewport = strip.frame.intersection(app.windows.firstMatch.frame)
    for _ in 0..<4 {
      let frame = item.frame
      if frame.minX >= viewport.minX && frame.maxX <= viewport.maxX { break }
      // This ScrollView's AX frame includes the navigation bar. Its centre is not the
      // timeline strip: drag at the observed button row instead.
      let origin = app.coordinate(withNormalizedOffset: .zero)
      let y = frame.midY - app.frame.minY
      origin.withOffset(CGVector(dx: viewport.minX + 24, dy: y))
        .press(
          forDuration: 0.05,
          thenDragTo: origin.withOffset(CGVector(dx: viewport.maxX - 24, dy: y)))
    }
    XCTAssertGreaterThanOrEqual(item.frame.minX, viewport.minX)
    XCTAssertLessThanOrEqual(item.frame.maxX, viewport.maxX)
    // Once posts scroll under the strip, the system reports the timeline's scroll edge at
    // the strip's buttons, so `isHittable` is false although a tap reaches the button. Check
    // that the button is on screen instead.
    XCTAssertTrue(item.exists)
    XCTAssertTrue(app.windows.firstMatch.frame.contains(item.frame), "\(item.frame)")
  }

  /// Chooses a Home timeline and waits until the strip shows it chosen. The strip centres the
  /// chosen title as it moves, and a tap on the title already chosen goes back to that
  /// timeline's top, so the next tap waits for this one to land.
  @MainActor
  func selectHomeFeed(_ id: String, app: XCUIApplication) {
    let item = app.buttons[id]
    revealHomeFeed(id, app: app)
    if !item.isSelected { item.tap() }
    XCTAssertTrue(waitForCondition(timeout: 5) { item.isSelected }, "\(id) was not chosen")
  }

  @MainActor
  func revealPostActions(_ app: XCUIApplication) {
    let more = app.buttons["post-more-actions"].firstMatch
    let page = timelinePage(app)
    for _ in 0..<12 where !more.isHittable { page.swipeUp() }
    XCTAssertTrue(more.waitForExistence(timeout: 10))
    XCTAssertTrue(more.isHittable)
    more.tap()
  }

  @MainActor func openXFilterSettings(_ app: XCUIApplication, keywords: Bool) {
    if !app.collectionViews["filtering-settings"].exists { openFilteringSettings(app) }
    let entry = app.buttons[keywords ? "open-x-muted-words" : "open-x-notification-filters"]
    XCTAssertTrue(entry.waitForExistence(timeout: 5))
    entry.tap()
  }

  @MainActor func waitForSwitchValue(_ toggle: XCUIElement, _ value: String) {
    let changed = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "value == %@", value), object: toggle)
    XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)
  }

  @MainActor func chooseSearchFilter(_ title: String, app: XCUIApplication) {
    let segments = app.segmentedControls["search-filter"]
    if segments.exists {
      segments.buttons[title].tap()
    } else {
      let menu = app.buttons["search-filter"]
      XCTAssertTrue(menu.waitForExistence(timeout: 5))
      menu.tap()
      app.buttons[title].firstMatch.tap()
    }
  }

  @MainActor func assertSearchFilter(_ title: String, app: XCUIApplication) {
    let segments = app.segmentedControls["search-filter"]
    if segments.exists {
      XCTAssertTrue(segments.buttons[title].isSelected)
    } else {
      let menu = app.buttons["search-filter"]
      XCTAssertTrue(menu.label.contains(title) || (menu.value as? String)?.contains(title) == true)
    }
  }

  @MainActor
  func waitForEnabled(_ element: XCUIElement, _ enabled: Bool) -> Bool {
    let expectation = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "enabled == %@", NSNumber(value: enabled)), object: element)
    return XCTWaiter.wait(for: [expectation], timeout: 5) == .completed
  }

  /// Tests read English labels, so the app launches in English whatever the Simulator uses.
  @MainActor
  func application(runID: UUID = UUID()) -> XCUIApplication {
    XCUIDevice.shared.orientation = .portrait
    let app = XCUIApplication()
    app.launchArguments = [
      "--roost-ui-test", runID.uuidString, "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
    ]
    return app
  }

  @MainActor
  func signIn(_ id: String, app: XCUIApplication) {
    openAccounts(app)
    let emptyAdd = app.buttons["add-account-empty"]
    let add = emptyAdd.exists ? emptyAdd : app.buttons["add-account"]
    XCTAssertTrue(add.waitForExistence(timeout: 5))
    add.tap()
    let account = app.buttons["synthetic-sign-in-\(id)"]
    XCTAssertTrue(account.waitForExistence(timeout: 5))
    account.tap()
    let finished = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: account)
    XCTAssertEqual(XCTWaiter.wait(for: [finished], timeout: 10), .completed)
    XCTAssertTrue(
      app.descendants(matching: .any)["reading-tabs"].firstMatch.waitForExistence(timeout: 10))
    openAccounts(app)
    XCTAssertTrue(app.buttons["select-account-\(id)"].waitForExistence(timeout: 10))
  }

  @MainActor
  func waitForActive(_ id: String, app: XCUIApplication) {
    openAccounts(app)
    let expectation = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "selected == true"),
      object: app.buttons["select-account-" + id])
    XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 5), .completed)
  }

  @MainActor
  func remove(_ id: String, isActive: Bool, app: XCUIApplication) {
    app.buttons["account-actions-\(id)"].tap()
    let menuItem = app.buttons["Remove from this device"].firstMatch
    XCTAssertTrue(menuItem.waitForExistence(timeout: 5))
    menuItem.tap()
    let confirm = app.alerts.buttons["Remove from this device"]
    XCTAssertTrue(confirm.waitForExistence(timeout: 5))
    let message =
      isActive
      ? "This is the account you're using now. This removes its saved session, drafts, attachments, history, settings, local filters and caches from this device. Other sessions on X are not affected."
      : "This removes this account’s saved session, drafts, attachments, history, settings, local filters and caches from this device. Other sessions on X are not affected."
    let matching = app.alerts.staticTexts.matching(NSPredicate(format: "label == %@", message))
    XCTAssertTrue(matching.firstMatch.exists)
    keep(app, "Synthetic account removal confirmation")
    confirm.tap()
    let gone = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == false"), object: app.buttons["select-account-\(id)"]
    )
    XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 5), .completed)
  }

  let welcome = "Welcome to Roost. This is local synthetic data; no request is sent to X."

  @MainActor
  func syntheticReader(_ arguments: [String] = []) -> XCUIApplication {
    let app = application()
    app.launchArguments +=
      [
        "--roost-synthetic-timelines", "--roost-synthetic-signed-in", "100001",
      ] + arguments
    app.launch()
    XCTAssertTrue(
      app.descendants(matching: .any)["reading-tabs"].firstMatch.waitForExistence(timeout: 10))
    let firstText =
      arguments.contains("--roost-synthetic-media-collection")
      ? "Four local media items for gallery reading." : welcome
    XCTAssertTrue(app.staticTexts[firstText].firstMatch.waitForExistence(timeout: 10))
    return app
  }

  @MainActor
  func keep(_ app: XCUIApplication, _ name: String) {
    // App-element crops can keep portrait bounds after a native rotation. Capture the
    // Simulator screen so landscape evidence contains the actual complete viewport.
    let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    attachment.name = name
    attachment.lifetime =
      ProcessInfo.processInfo.environment["ROOST_KEEP_UI_SCREENSHOTS"] == "1"
      ? .keepAlways : .deleteOnSuccess
    add(attachment)
  }

  @MainActor func tapAddAccount(_ app: XCUIApplication) {
    let empty = app.buttons["add-account-empty"]
    let button = empty.exists ? empty : app.buttons["add-account"]
    XCTAssertTrue(button.waitForExistence(timeout: 5))
    button.tap()
  }

  @MainActor func dismissConfirmation(
    _ app: XCUIApplication, cancelTitle: String = "Cancel"
  ) {
    let alert = app.alerts.firstMatch
    if alert.exists {
      let cancel = alert.buttons[cancelTitle]
      XCTAssertTrue(cancel.waitForExistence(timeout: 5))
      cancel.tap()
      XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
      return
    }
    let cancel = app.buttons[cancelTitle].firstMatch
    if cancel.exists && cancel.isHittable {
      cancel.tap()
      return
    }
    let outside = app.otherElements["PopoverDismissRegion"].firstMatch
    XCTAssertTrue(outside.waitForExistence(timeout: 5))
    outside.tap()
  }

  @MainActor func launchSyntheticPost(_ id: String, app: XCUIApplication) {
    app.terminate()
    if let index = app.launchArguments.firstIndex(of: "--roost-synthetic-route") {
      app.launchArguments.removeSubrange(index...index + 1)
    }
    app.launchArguments += ["--roost-synthetic-route", "roost://post?id=" + id]
    app.launch()
    XCTAssertTrue(app.navigationBars["Post"].waitForExistence(timeout: 10))
  }

  /// The height of the title text in the navigation bar titled `title`: about 22 pt inline and
  /// about 41 pt as a large title. The bar's own height would also count a search field.
  @MainActor
  func titleHeight(_ title: String, app: XCUIApplication) -> CGFloat {
    let text = app.navigationBars[title].descendants(matching: .any).matching(identifier: title)
      .firstMatch
    XCTAssertTrue(text.waitForExistence(timeout: 5))
    return text.frame.height
  }

  /// The generated post nearest the top of the visible page, with its distance from the visible
  /// top edge (below Home's feed strip or the navigation bar, and above the tab bar).
  @MainActor
  func topGeneratedPost(_ page: XCUIElement, app: XCUIApplication)
    -> (label: String, offset: CGFloat)?
  {
    let generated = NSPredicate(format: "label BEGINSWITH %@", "Generated synthetic post ")
    let bounds = page.frame
    let strip = app.buttons["home-feed-ranked"].firstMatch
    let navBar = app.navigationBars.firstMatch
    let tabBar = app.tabBars.firstMatch
    let top = max(
      bounds.minY,
      strip.exists ? strip.frame.maxY : (navBar.exists ? navBar.frame.maxY : bounds.minY))
    let bottom = tabBar.exists ? min(bounds.maxY, tabBar.frame.minY) : bounds.maxY
    return page.staticTexts.matching(generated).allElementsBoundByAccessibilityElement
      .map { ($0.label, $0.frame) }
      .filter { $0.1.maxY > top + 12 && $0.1.minY < bottom - 12 }
      .min { $0.1.minY < $1.1.minY }
      .map { ($0.0, $0.1.minY - top) }
  }

  /// The top generated post once scrolling has settled: it stays put between two looks a second
  /// apart, by which time the page has saved its anchor.
  @MainActor
  func settledTopPost(_ page: XCUIElement, app: XCUIApplication)
    -> (label: String, offset: CGFloat)?
  {
    var before = topGeneratedPost(page, app: app)
    var lastChange = ContinuousClock.now
    XCTAssertTrue(
      waitForCondition(timeout: 10) {
        let now = self.topGeneratedPost(page, app: app)
        guard let now else { return false }
        if now.label != before?.label || abs(now.offset - (before?.offset ?? 0)) >= 1 {
          before = now
          lastChange = .now
        }
        return lastChange.duration(to: .now) >= .seconds(1)
      })
    return before
  }

  @MainActor
  func visibleText(_ element: XCUIElement) -> String {
    ([element.label] + element.staticTexts.allElementsBoundByIndex.map(\.label))
      .joined(separator: " ")
  }
}
