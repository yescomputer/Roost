import Foundation
import UIKit
import XCTest

final class RoostComposerDraftsUITests: RoostUITestCase {
  @MainActor
  private func postSyntheticSharedPhoto(
    heic: Bool, description: String? = nil, gif: Bool = false, video: Bool = false
  ) {
    let app = application()
    app.launchArguments += ["--roost-synthetic-timelines", "--roost-synthetic-share"]
    if heic { app.launchArguments.append("--roost-synthetic-heic-share") }
    if gif { app.launchArguments.append("--roost-synthetic-gif-share") }
    if video { app.launchArguments.append("--roost-synthetic-video-share") }
    app.launch()
    openAccounts(app)
    tapAddAccount(app)
    XCTAssertTrue(app.buttons["synthetic-sign-in-100001"].waitForExistence(timeout: 5))
    app.buttons["synthetic-sign-in-100001"].tap()
    XCTAssertTrue(
      app.descendants(matching: .any)["drafts-list"].firstMatch.waitForExistence(timeout: 15))
    let row = app.buttons.matching(
      NSPredicate(format: "label CONTAINS %@", "Synthetic shared text")
    ).firstMatch
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    row.tap()
    XCTAssertTrue(app.navigationBars["Edit Draft"].waitForExistence(timeout: 5))
    XCTAssertTrue(
      app.staticTexts[video ? "Video" : gif ? "GIF" : "Photo"]
        .exists)
    expandComposerAttachments(app)
    if let description {
      let field = app.descendants(matching: .any).matching(
        NSPredicate(format: "identifier BEGINSWITH %@", "composer-alt-")
      ).firstMatch
      XCTAssertTrue(field.waitForExistence(timeout: 5))
      field.tap()
      field.typeText(description)
      saveComposerDraft(app)
      XCTAssertTrue(
        app.descendants(matching: .any)["composer-saved"].firstMatch.waitForExistence(timeout: 5))
      app.buttons["composer-close"].tap()
      openHomeMenuItem("open-drafts", title: "Drafts", app: app)
      XCTAssertTrue(row.waitForExistence(timeout: 5))
      row.tap()
      expandComposerAttachments(app)
      XCTAssertEqual(field.value as? String, description)
      keep(app, "Photo description restored from draft")
    }
    let post = app.buttons["composer-post"]
    XCTAssertTrue(post.isEnabled)
    post.tap()
    XCTAssertTrue(app.textViews["composer-text"].waitForNonExistence(timeout: 15))
    XCTAssertFalse(app.staticTexts["Synthetic shared text"].exists)
  }

  @MainActor
  func testSyntheticPostingLimitKeepsDraftAndDistinguishesUnknownOutcome() {
    for partial in [false, true] {
      let app = syntheticReader([
        partial ? "--roost-synthetic-publish-partial-limit" : "--roost-synthetic-publish-limit"
      ])
      defer { app.terminate() }
      app.buttons["compose"].tap()
      let editor = app.textViews["composer-text"]
      XCTAssertTrue(editor.waitForExistence(timeout: 5))
      let text = "An afternoon walk by the river."
      editor.tap()
      editor.typeText(text)
      let post = app.buttons["composer-post"]
      post.tap()
      let notice = app.staticTexts["composer-post-limited"].firstMatch
      XCTAssertTrue(notice.waitForExistence(timeout: 10))
      XCTAssertEqual(editor.value as? String, text)
      XCTAssertEqual(post.isEnabled, !partial)
      XCTAssertEqual(app.buttons["composer-review-profile"].exists, partial)
      XCTAssertEqual(app.staticTexts["Refusal codes: 344"].exists, !partial)
    }
  }

  @MainActor
  func testSyntheticDraftIsSavedReopenedAndDeleted() {
    let app = syntheticReader()
    app.buttons["compose"].tap()
    let editor = app.textViews["composer-text"]
    XCTAssertTrue(editor.waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["composer-add-media"].isHittable)
    XCTAssertTrue(app.buttons["composer-add-files"].isHittable)
    XCTAssertTrue(app.buttons["composer-add-poll"].isHittable)
    editor.tap()
    editor.typeText(String(repeating: "Line\n", count: 25))
    for id in ["composer-add-media", "composer-add-files", "composer-add-poll"] {
      XCTAssertTrue(app.buttons[id].isHittable, id)
      XCTAssertGreaterThanOrEqual(app.buttons[id].frame.height, 44)
    }
    editor.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 125))
    editor.typeText("A synthetic draft")
    XCTAssertTrue(
      waitFor(app.staticTexts["composer-remaining"], label: "263 left"),
      "Draft text: \(String(describing: editor.value))")
    saveComposerDraft(app)
    XCTAssertTrue(
      app.descendants(matching: .any)["composer-saved"].firstMatch.waitForExistence(timeout: 5))
    keep(app, "Saved draft")
    app.buttons["composer-close"].tap()
    openHomeMenuItem("open-drafts", title: "Drafts", app: app)
    let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "A synthetic draft"))
      .firstMatch
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    XCTAssertEqual(
      app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "draft-open-")).count, 1)
    XCTAssertTrue(app.staticTexts["On-device drafts"].exists)
    keep(app, "Drafts list")
    row.tap()
    XCTAssertTrue(app.navigationBars["Edit Draft"].waitForExistence(timeout: 5))
    XCTAssertEqual(app.textViews["composer-text"].value as? String, "A synthetic draft")
    keep(app, "Reopened draft")
    app.buttons["composer-close"].tap()
    XCTAssertTrue(app.buttons["drafts-done"].waitForExistence(timeout: 5))
    XCTAssertTrue(app.navigationBars["Drafts"].exists)
    openHomeMenuItem("open-drafts", title: "Drafts", app: app)
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    let cell = app.cells.containing(.button, identifier: row.identifier).firstMatch
    XCTAssertTrue(app.navigationBars["Drafts"].exists)
    XCTAssertTrue(cell.isHittable)
    cell.swipeLeft()
    let swipeDelete = app.buttons.matching(
      NSPredicate(format: "identifier BEGINSWITH %@", "draft-swipe-delete-")
    ).firstMatch
    XCTAssertTrue(swipeDelete.waitForExistence(timeout: 5))
    // The Undo bar takes the deletion back, so no confirmation comes first.
    swipeDelete.tap()
    XCTAssertFalse(app.alerts.firstMatch.exists)
    XCTAssertTrue(app.buttons["draft-delete-undo"].waitForExistence(timeout: 5))
    app.buttons["draft-delete-undo"].tap()
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    let actions = app.buttons.matching(
      NSPredicate(format: "identifier BEGINSWITH %@", "draft-actions-")
    ).firstMatch
    XCTAssertTrue(actions.isHittable)
    actions.tap()
    app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "draft-delete-action-"))
      .firstMatch.tap()
    XCTAssertTrue(app.staticTexts["No on-device drafts yet"].waitForExistence(timeout: 5))
  }

  @MainActor
  func testComposerKeepsFocusedBodyVisibleWithLandscapeAndLargestTextKeyboards() {
    continueAfterFailure = false
    defer { XCUIDevice.shared.orientation = .portrait }
    for largestText in [false, true] {
      let arguments =
        largestText
        ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] : []
      let app = syntheticReader(arguments)
      defer { app.terminate() }
      app.buttons["compose"].tap()
      let editor = app.textViews["composer-text"]
      XCTAssertTrue(editor.waitForExistence(timeout: 5))
      let minimumHeight =
        largestText
        ? UIFont.preferredFont(
          forTextStyle: .body,
          compatibleWith: UITraitCollection(
            preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)
        ).lineHeight : 44
      func requireVisibleEditor() {
        let visible = XCTNSPredicateExpectation(
          predicate: NSPredicate { _, _ in
            guard editor.exists, editor.isHittable, app.keyboards.firstMatch.exists else {
              return false
            }
            let tools = app.descendants(matching: .any)["composer-insert-tools"].firstMatch
            let top = app.buttons["composer-close"].frame.maxY
            var bottom = app.keyboards.firstMatch.frame.minY
            let predictions = app.otherElements["Typing Predictions"].firstMatch
            if predictions.exists { bottom = min(bottom, predictions.frame.minY) }
            if tools.exists { bottom = min(bottom, tools.frame.minY) }
            return editor.frame.minY >= top && editor.frame.maxY <= bottom
              && editor.frame.height >= minimumHeight
          }, object: nil)
        XCTAssertEqual(
          XCTWaiter.wait(for: [visible], timeout: 5), .completed,
          "editor=\(editor.frame), keyboard=\(app.keyboards.firstMatch.frame), toolbar=\(app.descendants(matching: .any)["composer-insert-tools"].firstMatch.frame), close=\(app.buttons["composer-close"].frame), minimum=\(minimumHeight)"
        )
        let identity = app.staticTexts["composer-account-username"]
        XCTAssertTrue(identity.exists)
        XCTAssertTrue(identity.isHittable)
        XCTAssertLessThanOrEqual(identity.frame.maxY, editor.frame.minY)
      }
      requireVisibleEditor()
      editor.typeText("A visible draft.")
      requireVisibleEditor()
      XCUIDevice.shared.orientation = .landscapeLeft
      requireVisibleEditor()
      editor.typeText(" Still visible.")
      requireVisibleEditor()
      keep(app, largestText ? "Largest composer in landscape" : "Composer in landscape")
      XCUIDevice.shared.orientation = .portrait
      requireVisibleEditor()
      keep(app, largestText ? "Largest text above keyboard" : "Composer after keyboard rotation")
    }
  }

  /// What the share extension left before any account existed becomes a draft of the account
  /// active when Roost next shows its pages, with its text, link and copied image; the drafts
  /// list opens by itself and nothing is posted (STORAGE-05, PLATFORM-03).
  @MainActor
  func testSharedItemBecomesADraftOfTheActiveAccount() {
    let app = application()
    app.launchArguments += ["--roost-synthetic-timelines", "--roost-synthetic-share"]
    app.launch()
    openAccounts(app)
    tapAddAccount(app)
    let account = app.buttons["synthetic-sign-in-100001"]
    XCTAssertTrue(account.waitForExistence(timeout: 5))
    account.tap()
    XCTAssertTrue(
      app.descendants(matching: .any)["drafts-list"].firstMatch.waitForExistence(timeout: 15))
    let row = app.buttons.matching(
      NSPredicate(format: "label CONTAINS %@", "Synthetic shared text")
    ).firstMatch
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    keep(app, "Shared item in drafts")
    row.tap()
    XCTAssertTrue(app.navigationBars["Edit Draft"].waitForExistence(timeout: 5))
    XCTAssertEqual(
      app.textViews["composer-text"].value as? String,
      "Synthetic shared text\nhttps://example.com/shared")
    XCTAssertTrue(app.staticTexts["Photo"].exists)
    keep(app, "Shared item opened as a draft")
  }

  /// A shared photo becomes a draft, and posting it uploads the photo before creating the post;
  /// the draft is gone once both are confirmed.
  @MainActor
  func testSyntheticSharedPhotoIsUploadedAndPosted() {
    postSyntheticSharedPhoto(heic: false)
  }

  /// Mention suggestions anchor near the active editing line without duplicating inline lists,
  /// restore the insertion point after selection, and preserve hashtag completion (UI-06).
  @MainActor
  func testComposerAnchoredMentionSuggestionsWorkMidBodyAndKeepHashtags() {
    let app = syntheticReader()
    app.buttons["compose"].tap()
    let editor = app.textViews["composer-text"]
    XCTAssertTrue(editor.waitForExistence(timeout: 5))
    editor.tap()
    editor.typeText("Line one\nLine two @sy")

    let popover = app.descendants(matching: .any)["composer-suggestions-popover"].firstMatch
    XCTAssertTrue(popover.waitForExistence(timeout: 5))
    XCTAssertFalse(app.descendants(matching: .any)["composer-suggestions-inline"].exists)
    XCTAssertEqual(
      app.descendants(matching: .any).matching(identifier: "composer-scroll").count, 1)
    XCTAssertTrue(popover.staticTexts["Suggestions"].exists)
    if app.keyboards.firstMatch.exists {
      XCTAssertLessThanOrEqual(popover.frame.maxY, app.keyboards.firstMatch.frame.minY + 2)
    }

    let candidate = app.buttons["composer-suggestion-mention-900001"].firstMatch
    XCTAssertTrue(candidate.waitForExistence(timeout: 5))
    XCTAssertTrue(popover.buttons["composer-suggestion-mention-900001"].exists)
    XCTAssertTrue(candidate.label.contains("Roost Synthetic"))
    XCTAssertTrue(candidate.label.contains("@roost_synthetic"))
    XCTAssertGreaterThanOrEqual(candidate.frame.height, 44)
    candidate.tap()
    editor.typeText("#ro")
    let topic = app.buttons["composer-suggestion-topic-#roost"].firstMatch
    XCTAssertTrue(topic.waitForExistence(timeout: 5))
    topic.tap()
    let value = editor.value as? String ?? ""
    XCTAssertTrue(value.contains("@roost_synthetic"))
    XCTAssertTrue(value.contains("#roost"))
  }

  /// Shared multi-attachment drafts stay idle while editing locally and show per-attachment
  /// upload status only once publishing begins (MEDIA-12).
  @MainActor
  func testSyntheticMultiAttachmentDraftStaysIdleLocallyAndPublishes() {
    let app = application()
    app.launchArguments += [
      "--roost-synthetic-timelines", "--roost-synthetic-share",
      "--roost-synthetic-photo-video-share",
    ]
    app.launch()
    openAccounts(app)
    tapAddAccount(app)
    XCTAssertTrue(app.buttons["synthetic-sign-in-100001"].waitForExistence(timeout: 5))
    app.buttons["synthetic-sign-in-100001"].tap()
    XCTAssertTrue(
      app.descendants(matching: .any)["drafts-list"].firstMatch.waitForExistence(timeout: 15))
    let row = app.buttons.matching(
      NSPredicate(format: "label CONTAINS %@", "Synthetic shared text")
    ).firstMatch
    XCTAssertTrue(row.waitForExistence(timeout: 5))
    row.tap()
    XCTAssertTrue(app.navigationBars["Edit Draft"].waitForExistence(timeout: 5))
    let attachments = app.descendants(matching: .any).matching(
      NSPredicate(format: "identifier BEGINSWITH %@", "composer-attachment-details-"))
    XCTAssertEqual(attachments.count, 2)
    XCTAssertEqual(
      app.buttons.matching(
        NSPredicate(format: "identifier BEGINSWITH %@", "composer-attachment-retry-")
      ).count, 0)
    app.buttons["composer-post"].tap()
    XCTAssertTrue(app.textViews["composer-text"].waitForNonExistence(timeout: 15))
  }

  @MainActor
  func testContinueAsThreadWithPhotoAndALT() {
    continueAfterFailure = false
    let app = syntheticReader()
    app.buttons["compose"].tap()
    let editor = app.textViews["composer-text"]
    XCTAssertTrue(editor.waitForExistence(timeout: 5))
    editor.tap()
    editor.typeText("Thread opening with photo")
    let continueButton = app.buttons["composer-continue-thread"]
    XCTAssertTrue(continueButton.waitForExistence(timeout: 5))
    // Pick a built-in photo from the simulator PhotosPicker.
    let addMedia = app.buttons["composer-add-media"]
    XCTAssertTrue(addMedia.waitForExistence(timeout: 5))
    addMedia.tap()
    let photoCell = app.images.matching(
      NSPredicate(format: "label CONTAINS[c] %@", "Photo")
    ).firstMatch
    XCTAssertTrue(photoCell.waitForExistence(timeout: 10), "PhotosPicker photo cell did not appear")
    photoCell.tap()
    let addPickerButton = app.buttons["Add"].firstMatch
    if addPickerButton.waitForExistence(timeout: 3) {
      addPickerButton.tap()
    }
    let detailsToggle = app.buttons.matching(
      NSPredicate(format: "identifier BEGINSWITH %@", "composer-attachment-toggle-")
    ).firstMatch
    XCTAssertTrue(detailsToggle.waitForExistence(timeout: 10), "Attachment did not import")
    expandComposerAttachments(app)
    let altField = app.descendants(matching: .any).matching(
      NSPredicate(format: "identifier BEGINSWITH %@", "composer-alt-")
    ).firstMatch
    XCTAssertTrue(altField.waitForExistence(timeout: 5))
    altField.tap()
    altField.typeText("Sunset over the bay")
    // Before the fix, Continue as Thread disappears once a photo is attached.
    XCTAssertTrue(
      continueButton.waitForExistence(timeout: 5),
      "composer-continue-thread vanished after adding photo and ALT")
    continueButton.tap()
    let threadEditor = app.descendants(matching: .any)["thread-editor"].firstMatch
    XCTAssertTrue(threadEditor.waitForExistence(timeout: 10))
    let partTexts = app.textFields.matching(
      NSPredicate(format: "identifier BEGINSWITH %@", "thread-text-"))
    XCTAssertTrue(partTexts.firstMatch.waitForExistence(timeout: 5))
    XCTAssertEqual(partTexts.count, 2)
    XCTAssertEqual(partTexts.element(boundBy: 0).value as? String, "Thread opening with photo")
    // Part 1 should display its attachment thumbnail.
    let thumbnail = app.descendants(matching: .any).matching(
      NSPredicate(format: "identifier BEGINSWITH %@", "thread-attachment-")
    ).firstMatch
    XCTAssertTrue(thumbnail.waitForExistence(timeout: 5))
    keep(app, "Thread editor after continuing with photo")
    let firstEditButton = app.buttons.matching(
      NSPredicate(format: "identifier BEGINSWITH %@", "thread-edit-part-")
    ).firstMatch
    XCTAssertTrue(firstEditButton.waitForExistence(timeout: 5))
    // Open Part 1 details and verify ALT survived verbatim.
    firstEditButton.tap()
    expandComposerAttachments(app)
    let partAltField = app.descendants(matching: .any).matching(
      NSPredicate(format: "identifier BEGINSWITH %@", "composer-alt-")
    ).firstMatch
    XCTAssertTrue(partAltField.waitForExistence(timeout: 5))
    XCTAssertEqual(partAltField.value as? String, "Sunset over the bay")
    app.buttons["composer-close"].tap()
    XCTAssertTrue(threadEditor.waitForExistence(timeout: 5))
    // Write Part 2, close and save as draft, then reopen from Drafts.
    let part2 = partTexts.element(boundBy: 1)
    part2.tap()
    part2.typeText("Second thread part")
    app.buttons["thread-close"].tap()
    let saveDraftButton = app.alerts.buttons["Save draft"].firstMatch
    XCTAssertTrue(saveDraftButton.waitForExistence(timeout: 5))
    saveDraftButton.tap()
    XCTAssertTrue(threadEditor.waitForNonExistence(timeout: 10))
    openHomeMenuItem("open-drafts", title: "Drafts", app: app)
    let threadRow = app.buttons.matching(
      NSPredicate(format: "label CONTAINS %@", "Thread opening with photo")
    ).firstMatch
    XCTAssertTrue(threadRow.waitForExistence(timeout: 5))
    threadRow.tap()
    XCTAssertTrue(threadEditor.waitForExistence(timeout: 10))
    XCTAssertEqual(partTexts.element(boundBy: 0).value as? String, "Thread opening with photo")
    XCTAssertEqual(partTexts.element(boundBy: 1).value as? String, "Second thread part")
    let reopenedEditButton = app.buttons.matching(
      NSPredicate(format: "identifier BEGINSWITH %@", "thread-edit-part-")
    ).firstMatch
    reopenedEditButton.tap()
    expandComposerAttachments(app)
    let reopenedAltField = app.descendants(matching: .any).matching(
      NSPredicate(format: "identifier BEGINSWITH %@", "composer-alt-")
    ).firstMatch
    XCTAssertTrue(reopenedAltField.waitForExistence(timeout: 5))
    XCTAssertEqual(reopenedAltField.value as? String, "Sunset over the bay")
    app.buttons["composer-close"].tap()
    app.buttons["thread-close"].tap()
    XCTAssertTrue(app.buttons["drafts-done"].waitForExistence(timeout: 5))
    app.buttons["drafts-done"].tap()

    // Second pass: add photo + ALT -> Continue as Thread -> Discard thread -> confirm not saved.
    app.buttons["compose"].tap()
    XCTAssertTrue(editor.waitForExistence(timeout: 5))
    editor.tap()
    editor.typeText("Will discard after continuing")
    addMedia.tap()
    XCTAssertTrue(photoCell.waitForExistence(timeout: 10))
    photoCell.tap()
    if addPickerButton.waitForExistence(timeout: 3) {
      addPickerButton.tap()
    }
    XCTAssertTrue(detailsToggle.waitForExistence(timeout: 10))
    XCTAssertTrue(continueButton.waitForExistence(timeout: 5))
    continueButton.tap()
    XCTAssertTrue(threadEditor.waitForExistence(timeout: 10))
    app.buttons["thread-close"].tap()
    let discardButton = app.alerts.buttons["thread-discard"].firstMatch
    XCTAssertTrue(discardButton.waitForExistence(timeout: 5))
    discardButton.tap()
    XCTAssertTrue(threadEditor.waitForNonExistence(timeout: 10))
    openHomeMenuItem("open-drafts", title: "Drafts", app: app)
    XCTAssertFalse(
      app.buttons.matching(
        NSPredicate(format: "label CONTAINS %@", "Will discard after continuing")
      ).firstMatch.waitForExistence(timeout: 2))
  }
}
