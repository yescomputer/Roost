import Foundation
import RoostDomain
import Testing

@testable import RoostUI

struct ListEditorValidationTests {
  @Test func emptyAndWhitespaceOnlyNamesWithinLimitShowNoErrors() {
    let empty = ListDetails(name: "", description: "", isPrivate: true)
    let emptyResult = ListEditorValidation.evaluate(empty)
    #expect(!empty.isValid)
    #expect(emptyResult.issues.isEmpty)
    #expect(!emptyResult.nameOverLimit)
    #expect(!emptyResult.descriptionOverLimit)
    #expect(!emptyResult.nameStartsWithNumber)

    let spaces = ListDetails(name: "   \n ", description: "", isPrivate: true)
    let spacesResult = ListEditorValidation.evaluate(spaces)
    #expect(!spaces.isValid)
    #expect(spacesResult.issues.isEmpty)
  }

  @Test func exactUTF16LimitsAreValidWithoutIssues() {
    let exactName = String(repeating: "a", count: 25)
    let exactDescription = String(repeating: "b", count: 100)
    let details = ListDetails(name: exactName, description: exactDescription, isPrivate: false)
    let result = ListEditorValidation.evaluate(details)
    #expect(details.isValid)
    #expect(result.nameCount == 25)
    #expect(result.descriptionCount == 100)
    #expect(!result.nameOverLimit)
    #expect(!result.descriptionOverLimit)
    #expect(result.issues.isEmpty)
  }

  @Test func nameAndDescriptionOverflowUseUTF16CountsMatchingListDetails() {
    let overName = ListDetails(
      name: String(repeating: "a", count: 28), description: "", isPrivate: true)
    let overNameResult = ListEditorValidation.evaluate(overName)
    #expect(!overName.isValid)
    #expect(overNameResult.nameCount == 28)
    #expect(overNameResult.nameOverLimit)
    #expect(overNameResult.issues == [.nameTooLong(overflow: 3)])

    // 13 emoji = 26 UTF-16 code units -> 1 character over the 25 UTF-16 limit.
    let emojiName = ListDetails(
      name: String(repeating: "😀", count: 13), description: "", isPrivate: true)
    let emojiResult = ListEditorValidation.evaluate(emojiName)
    #expect(!emojiName.isValid)
    #expect(emojiResult.nameCount == 26)
    #expect(emojiResult.issues == [.nameTooLong(overflow: 1)])

    let overDescription = ListDetails(
      name: "Reading", description: String(repeating: "x", count: 105), isPrivate: true)
    let overDescResult = ListEditorValidation.evaluate(overDescription)
    #expect(!overDescription.isValid)
    #expect(overDescResult.descriptionCount == 105)
    #expect(overDescResult.descriptionOverLimit)
    #expect(overDescResult.issues == [.descriptionTooLong(overflow: 5)])
  }

  @Test func leadingDigitAndCombinedViolationsReportAllReasonsInOrder() {
    let leadingDigit = ListDetails(name: "1List", description: "", isPrivate: true)
    let leadingResult = ListEditorValidation.evaluate(leadingDigit)
    #expect(!leadingDigit.isValid)
    #expect(leadingResult.nameStartsWithNumber)
    #expect(leadingResult.issues == [.nameStartsWithNumber])

    let combined = ListDetails(
      name: "9" + String(repeating: "a", count: 27),
      description: String(repeating: "d", count: 102),
      isPrivate: true)
    let combinedResult = ListEditorValidation.evaluate(combined)
    #expect(!combined.isValid)
    #expect(combinedResult.nameStartsWithNumber)
    #expect(combinedResult.nameOverLimit)
    #expect(combinedResult.descriptionOverLimit)
    #expect(
      combinedResult.issues == [
        .nameStartsWithNumber,
        .nameTooLong(overflow: 3),
        .descriptionTooLong(overflow: 2),
      ])
  }
}
