import Foundation
import UIKit
import XCTest

final class RoostAccountSettingsUITests: RoostUITestCase {
  @MainActor
  func testWelcomeScreenLoadsWithoutAnAccount() {
    let app = application()
    app.launch()
    XCTAssertEqual(app.staticTexts.matching(identifier: "Roost").count, 1)
    let purpose = app.staticTexts["welcome-purpose"]
    XCTAssertTrue(purpose.waitForExistence(timeout: 5))
    XCTAssertEqual(purpose.label, "Open-source, free, native, ad-free")
    let add = app.buttons["add-account-empty"]
    XCTAssertTrue(add.waitForExistence(timeout: 5))
    XCTAssertEqual(app.buttons.matching(identifier: "add-account-empty").count, 1)
    XCTAssertFalse(app.buttons["add-account"].exists)
    XCTAssertFalse(app.buttons["open-settings"].exists)
    keep(app, "Welcome")
    add.tap()
    XCTAssertTrue(app.buttons["login-cancel"].waitForExistence(timeout: 5))
    app.buttons["login-cancel"].tap()
    XCTAssertTrue(add.waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["add-account"].exists)
    XCTAssertFalse(app.buttons["open-settings"].exists)
  }

  @MainActor
  func testWelcomeScreenIsLocalizedInSimplifiedChinese() {
    let app = XCUIApplication()
    app.launchArguments = [
      "--roost-ui-test", UUID().uuidString, "-AppleLanguages", "(zh-Hans)", "-AppleLocale",
      "zh_CN",
    ]
    app.launch()
    XCTAssertTrue(app.staticTexts["Roost"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.staticTexts["开源、免费、原生、无广告"].exists)
    XCTAssertTrue(app.buttons["用 X 账号登录"].exists)
    XCTAssertFalse(app.buttons["add-account"].exists)
    XCTAssertFalse(app.buttons["open-settings"].exists)
    keep(app, "Welcome in Simplified Chinese")
  }

  @MainActor
  func testMultiAccountLoginSwitchRestoreAndRemoval() {
    let app = application()
    app.launch()
    signIn("100001", app: app)
    signIn("100002", app: app)
    app.buttons["select-account-100001"].tap()
    // Switching to another account closes the panel; the account drawer is where it opens
    // again.
    XCTAssertTrue(app.buttons["add-account"].waitForNonExistence(timeout: 5))
    XCTAssertFalse(app.navigationBars.buttons["manage-accounts"].exists)
    XCTAssertFalse(app.buttons["drawer-avatar"].exists)
    openAccountDrawer(app)
    XCTAssertTrue(app.buttons["manage-accounts"].exists)
    // The other account is one tap away in the drawer; switching lands on its Home with the
    // drawer closed.
    let other = app.buttons["drawer-account-100002"]
    XCTAssertTrue(other.waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["drawer-account-100001"].exists)
    other.tap()
    XCTAssertTrue(app.buttons["drawer-avatar"].waitForNonExistence(timeout: 10))
    waitForActive("100002", app: app)
    closeAccounts(app)
    openAccountDrawer(app)
    app.buttons["drawer-account-100001"].tap()
    XCTAssertTrue(app.buttons["drawer-avatar"].waitForNonExistence(timeout: 10))
    waitForActive("100001", app: app)
    let attachment = XCTAttachment(screenshot: app.screenshot())
    attachment.name = "Synthetic multi-account UI"
    attachment.lifetime = .keepAlways
    add(attachment)
    app.terminate()
    app.launch()
    waitForActive("100001", app: app)
    XCTAssertTrue(app.buttons["select-account-100002"].exists)
    remove("100002", isActive: false, app: app)
    waitForActive("100001", app: app)
    remove("100001", isActive: true, app: app)
    XCTAssertTrue(app.staticTexts["welcome-purpose"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["add-account-empty"].exists)
    XCTAssertFalse(app.buttons["add-account"].exists)
    XCTAssertFalse(app.buttons["open-settings"].exists)
    app.terminate()
    app.launch()
    XCTAssertTrue(app.staticTexts["welcome-purpose"].waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["add-account"].exists)
    XCTAssertFalse(app.buttons["open-settings"].exists)
  }

  /// A saved account whose sign-in is gone still opens into the reading tabs so local data stays
  /// reachable, without popping up login or switching accounts. Empty timelines and the accounts
  /// panel explain the reason and let the person sign in again directly.
  @MainActor
  func testLostSignInKeepsTabsAndOffersRecoveryInTimelineAndAccounts() {
    let app = application()
    app.launch()
    signIn("100001", app: app)
    app.terminate()
    app.launchArguments.append("--roost-synthetic-lost-sign-in")
    app.launch()

    let tabs = app.descendants(matching: .any)["reading-tabs"].firstMatch
    XCTAssertTrue(tabs.waitForExistence(timeout: 10))
    XCTAssertFalse(app.buttons["synthetic-sign-in-100001"].exists)
    let recovery = app.descendants(matching: .any)["timeline-auth-recovery"].firstMatch
    XCTAssertTrue(recovery.waitForExistence(timeout: 10))
    let reason = app.descendants(matching: .any)["timeline-auth-recovery-reason"].firstMatch
    XCTAssertTrue(
      reason.label.contains("This device no longer has this account's sign-in. Sign in again."))
    XCTAssertTrue(reason.label.contains("Drafts, history and settings on this device are kept."))
    keep(app, "Lost sign-in recovery inside reading tabs")

    app.buttons["timeline-recovery-manage"].tap()
    XCTAssertTrue(
      app.descendants(matching: .any)["account-recovery-card"].firstMatch
        .waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["account-recovery-sign-in"].exists)
    XCTAssertTrue(app.buttons["select-account-100001"].exists)
    app.buttons["accounts-done"].tap()
    XCTAssertTrue(app.buttons["select-account-100001"].waitForNonExistence(timeout: 5))
    XCTAssertTrue(recovery.exists)

    let signInAgain = app.buttons["timeline-recovery-sign-in"]
    signInAgain.tap()
    XCTAssertTrue(app.buttons["login-cancel"].waitForExistence(timeout: 5))
    app.buttons["login-cancel"].tap()
    XCTAssertTrue(signInAgain.waitForExistence(timeout: 5))
    XCTAssertTrue(tabs.exists)

    signInAgain.tap()
    let account = app.buttons["synthetic-sign-in-100001"]
    XCTAssertTrue(account.waitForExistence(timeout: 5))
    account.tap()
    XCTAssertTrue(tabs.waitForExistence(timeout: 10))
    XCTAssertTrue(recovery.waitForNonExistence(timeout: 10))
    waitForActive("100001", app: app)
  }

  @MainActor
  func testSlowStartupCanStopAndContinueWithoutLosingTheSavedAccount() {
    let app = application()
    app.launchArguments += ["--roost-synthetic-timelines"]
    app.launch()
    signIn("100001", app: app)
    closeAccounts(app)
    let home = app.staticTexts[
      "Welcome to Roost. This is local synthetic data; no request is sent to X."
    ].firstMatch
    XCTAssertTrue(home.waitForExistence(timeout: 10))
    app.terminate()
    app.launchArguments.append("--roost-slow-startup")
    app.launch()
    let cancel = app.buttons["cancel-startup"]
    XCTAssertTrue(cancel.waitForExistence(timeout: 5))
    cancel.tap()
    XCTAssertTrue(app.staticTexts["Stopping…"].waitForExistence(timeout: 3))
    XCTAssertFalse(home.exists)
    XCTAssertFalse(app.buttons["continue-startup"].exists)
    keep(app, "Slow startup stopping at a storage boundary")
    let resume = app.buttons["continue-startup"]
    XCTAssertTrue(resume.waitForExistence(timeout: 35))
    XCTAssertFalse(home.exists)
    resume.tap()
    XCTAssertTrue(home.waitForExistence(timeout: 10))
    app.terminate()
    app.launchArguments.removeAll { $0 == "--roost-slow-startup" }
    app.launch()
    XCTAssertTrue(home.waitForExistence(timeout: 10))
  }

  /// A link the system hands to Roost before any account exists waits for sign-in, then lands
  /// on its page instead of being dropped (PLATFORM-04).
  @MainActor
  func testSystemOpenedLinkWaitsForSignInThenOpensItsPage() throws {
    let app = application()
    app.launchArguments.append("--roost-synthetic-timelines")
    app.launch()
    app.open(try XCTUnwrap(URL(string: "roost://user?id=900002")))
    openAccounts(app)
    tapAddAccount(app)
    XCTAssertTrue(app.buttons["synthetic-sign-in-100001"].waitForExistence(timeout: 5))
    app.buttons["synthetic-sign-in-100001"].tap()
    // Signing in flushes the pending link straight to the profile; the accounts sheet closes
    // with the navigation, so it is only dismissed if it is still up.
    let done = app.buttons["accounts-done"]
    if done.waitForExistence(timeout: 5) { done.tap() }
    XCTAssertTrue(app.navigationBars["Profile"].waitForExistence(timeout: 15))
    XCTAssertTrue(
      app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Synthetic Reader"))
        .firstMatch.waitForExistence(timeout: 10))
    keep(app, "Opened profile link")
  }

  /// Cloud translation services can be configured, tested with a synthetic sample, explicitly
  /// authorized per destination, and switched back to built-in X translation without sending
  /// real network requests.
  @MainActor
  func testTranslationSettingsConfigureTestAndAuthorize() {
    let app = syntheticReader()
    openSettings(app)
    let translationEntry = app.buttons["open-translation-settings"].firstMatch
    XCTAssertTrue(translationEntry.waitForExistence(timeout: 5))
    translationEntry.tap()

    XCTAssertTrue(app.buttons["translation-service-x"].waitForExistence(timeout: 5))
    let addButton = app.buttons["translation-add-service"].firstMatch
    XCTAssertTrue(addButton.waitForExistence(timeout: 5))
    addButton.tap()

    let nameField = app.textFields["translation-editor-name"].firstMatch
    XCTAssertTrue(nameField.waitForExistence(timeout: 5))
    nameField.tap()
    nameField.typeText("Synthetic OpenAI")

    let modelField = app.textFields["translation-editor-model"].firstMatch
    XCTAssertTrue(modelField.waitForExistence(timeout: 5))
    modelField.tap()
    modelField.typeText("gpt-test")

    let keyField = app.secureTextFields["translation-editor-api-key"].firstMatch
    XCTAssertTrue(keyField.waitForExistence(timeout: 5))
    keyField.tap()
    keyField.typeText("sk-synthetic-valid")

    let testButton = app.buttons["translation-editor-test"].firstMatch
    XCTAssertTrue(testButton.waitForExistence(timeout: 5))
    testButton.tap()
    XCTAssertTrue(
      app.descendants(matching: .any)["translation-test-success"].firstMatch.waitForExistence(
        timeout: 10))

    app.buttons["translation-service-save"].firstMatch.tap()
    XCTAssertTrue(app.buttons["translation-service-x"].waitForExistence(timeout: 5))
  }
}
