import Foundation
import UIKit
import XCTest

final class RoostExploreSearchUITests: RoostUITestCase {
  // CE-19 uses Debug synthetic services for deterministic UI and recovery paths.
  @MainActor func testExploreSearchEntrySegmentsStoryAndReadOnlySummary() {
    let app = syntheticReader()
    defer { app.terminate() }
    openTab("Search", app: app)
    app.buttons["open-explore"].tap()
    let segments = app.buttons["explore-segments"]
    XCTAssertTrue(segments.waitForExistence(timeout: 5))
    segments.tap()
    app.buttons["Sports"].tap()
    XCTAssertTrue(segments.label.contains("Sports"))
    XCTAssertFalse(app.staticTexts["explore-frame-unavailable"].exists)
    XCTAssertFalse(app.staticTexts["explore-refresh-hint"].exists)
    XCTAssertTrue(app.buttons["explore-refresh"].isHittable)
    let empty = app.descendants(matching: .any)["explore-empty-section"].firstMatch
    XCTAssertTrue(empty.waitForExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["Try another section or check again later."].exists)
    segments.tap()
    app.buttons["News"].tap()
    XCTAssertTrue(empty.waitForExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["Try another section or check again later."].exists)
    segments.tap()
    app.buttons["For you"].tap()
    XCTAssertFalse(app.staticTexts["SYNTHETIC promoted hidden"].exists)
    let trend = app.buttons["explore-trend-target"].firstMatch
    XCTAssertTrue(trend.waitForExistence(timeout: 10))
    XCTAssertGreaterThanOrEqual(trend.frame.height, 44)
    XCTAssertGreaterThan(trend.frame.width, app.frame.width * 0.6)
    trend.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
    XCTAssertTrue(app.staticTexts["news-story-summary"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["news-story-disclaimer"].label.contains("Grok"))
    let tabs = app.segmentedControls["news-story-tabs"]
    tabs.buttons["Latest"].tap()
    XCTAssertTrue(tabs.buttons["Latest"].isSelected)
    XCTAssertTrue(app.staticTexts[welcome].firstMatch.waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["Ask Grok"].exists)
  }

  @MainActor
  func testSearchListsUseAnUnclippedMenuAtLargestTextSize() {
    let app = syntheticReader([
      "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
    ])
    defer { app.terminate() }
    openTab("Search", app: app)
    // The result types belong to a search: the idle page shows none until the field opens,
    // and a type chosen before submitting still applies.
    XCTAssertFalse(app.buttons["search-filter"].exists)
    let field = app.searchFields.firstMatch
    XCTAssertTrue(field.waitForExistence(timeout: 5))
    field.tap()
    let menu = app.buttons["search-filter"]
    XCTAssertTrue(menu.waitForExistence(timeout: 5))
    XCTAssertTrue(menu.isHittable)
    XCTAssertLessThanOrEqual(menu.frame.maxX, app.frame.maxX)
    menu.tap()
    for title in ["Top", "Latest", "People", "Photos", "Videos", "Lists"] {
      XCTAssertTrue(app.buttons[title].firstMatch.exists)
    }
    app.buttons["Lists"].firstMatch.tap()
    field.tap()
    field.typeText("Reading\n")
    XCTAssertTrue(app.staticTexts["Synthetic List"].firstMatch.waitForExistence(timeout: 10))
    assertSearchFilter("Lists", app: app)
    let owner = app.staticTexts["@roost_synthetic"].firstMatch
    let members = app.staticTexts["3"].firstMatch
    let followers = app.staticTexts["1.2K"].firstMatch
    XCTAssertTrue(app.staticTexts["Members"].firstMatch.exists)
    XCTAssertTrue(app.staticTexts["Followers"].firstMatch.exists)
    let title = app.staticTexts["Synthetic List"].firstMatch
    XCTAssertGreaterThan(members.frame.minY, owner.frame.maxY - 1)
    XCTAssertGreaterThan(followers.frame.minY, members.frame.maxY - 1)
    XCTAssertLessThanOrEqual(members.frame.height, title.frame.height + 4)
    keep(app, "Largest text keeps all six search types reachable")
  }
}
