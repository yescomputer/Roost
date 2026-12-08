import Foundation
import RoostIdentity
import RoostUI
import Testing

struct SearchModelTests {
  private let owner = AccountRef(id: AccountID(userID: "fixture"), sessionGeneration: 1)
  @Test
  func explicitHandlesOpenProfilesWithoutTurningOrdinaryWordsIntoProfileResults() {
    #expect(SearchModel.profileUsername(in: "  @Roost_123\n", peopleOnly: false) == "roost_123")
    #expect(SearchModel.profileUsername(in: "Roost_123", peopleOnly: true) == "roost_123")
    #expect(SearchModel.profileUsername(in: "Roost_123", peopleOnly: false) == nil)
    #expect(
      SearchModel.profileUsername(in: "@123456789012345", peopleOnly: false) == "123456789012345")
    for input in ["", "@", "@@roost", "@name space", "@name/path", "@中文", "@1234567890123456"] {
      #expect(SearchModel.profileUsername(in: input, peopleOnly: true) == nil)
    }
  }
  @Test @MainActor
  func returningToTheSameSessionKeepsTheSubmittedQueryAndItsPageIdentity() {
    let model = SearchModel()
    model.bind(owner)
    model.submit(text: "SwiftUI", filter: "live", account: owner)
    let submitted = model.selection
    // The page's task is rerun after navigation and tab changes.
    model.bind(owner)
    model.update(text: "SwiftUI", filter: "live", account: owner)
    #expect(model.selection == submitted)
    model.bind(AccountRef(id: owner.id, sessionGeneration: 2))
    #expect(model.selection == nil)
    model.submit(text: "SwiftUI", filter: "live", account: owner)
    model.bind(AccountRef(id: AccountID(userID: "another"), sessionGeneration: 1))
    #expect(model.selection == nil)
  }
  @Test @MainActor
  func test_SETTINGS_04_onlySubmittedInputPublishesAndRepeatedValuesAreDeduplicated() {
    let model = SearchModel()
    for text in ["s", "sw", "swi", "swift", "pin", "拼音"] {
      model.update(text: text, filter: nil, account: owner)
      #expect(model.selection == nil)
    }
    model.submit(text: "  拼音\n", filter: nil, account: owner)
    let submitted = model.selection
    #expect(submitted?.query.filter == "拼音")
    model.submit(text: "拼音", filter: nil, account: owner)
    #expect(model.selection == submitted)
    model.update(text: "新输入", filter: nil, account: owner)
    #expect(model.selection == submitted)
  }
  @Test @MainActor
  func endingEditingRetainsResultsUntilAnExplicitClearOrEmptySubmission() {
    let model = SearchModel()
    model.submit(text: "#中文", filter: "live", account: owner)
    #expect(model.selection?.query.child == "live")
    let submitted = model.selection
    model.update(text: " \n ", filter: "live", account: owner)
    #expect(model.selection == submitted)
    model.submit(text: " \n ", filter: nil, account: owner)
    #expect(model.selection == nil)
    model.submit(text: "query", filter: nil, account: owner)
    model.cancel()
    #expect(model.selection == nil)
  }
  @Test @MainActor
  func filtersAndAccountGenerationsInvalidateOldSearchOwnership() {
    let model = SearchModel()
    model.submit(text: "query", filter: nil, account: owner)
    model.update(text: "query", filter: "user", account: owner)
    #expect(model.selection?.query.child == nil)
    model.submit(text: "query", filter: "user", account: owner)
    #expect(model.selection?.query.child == "user")
    let changed = AccountRef(id: owner.id, sessionGeneration: 2)
    model.update(text: "query", filter: "user", account: changed)
    #expect(model.selection == nil)
    model.submit(text: "query", filter: "user", account: changed)
    #expect(model.selection?.account == changed)
  }
}
