import Foundation
import RoostIdentity
import RoostUI
import Testing

struct SearchRefinementTests {
  @Test func completeObservedFormKeepsLiteralStructure() throws {
    var d = SearchRefinement(term: "coffee notes")
    d.exactPhrase = "quiet morning"
    d.anyWords = "tea cocoa"
    d.excludedWords = "noise rush"
    d.hashtags = "reading books"
    d.author = "X"
    d.recipient = "OpenAI"
    d.mentioning = "NASA"
    d.languageCode = "en"
    d.minimumReplies = "1"
    d.minimumLikes = "2"
    d.minimumReposts = "3"
    d.sinceInput = "2026-10-01"
    d.untilInput = "2026-10-20"
    d.linksOnly = true
    d.repliesOnly = true
    d.peopleYouFollow = true
    #expect(
      try d.query(availableLanguages: ["en"])
        == "coffee notes \"quiet morning\" (tea OR cocoa) -noise -rush (#reading OR #books) lang:en (from:X) (to:OpenAI) (@NASA) min_replies:1 min_faves:2 min_retweets:3 until:2026-10-20 since:2026-10-01 filter:links filter:replies filter:follows"
    )
  }
  @Test func quotedWordsCannotBecomeOperators() throws {
    var d = SearchRefinement(term: "from:x -foo OR (#tag) @name $value")
    #expect(try d.query() == "\"from:x\" \"-foo\" \"OR\" \"(#tag)\" \"@name\" \"$value\"")
    d.excludedWords = "from:x -foo OR"
    #expect(try d.query().hasSuffix("-\"from:x\" -\"-foo\" -\"OR\""))
  }
  @Test @MainActor func plainSearchRetainsUserOperatorsAndListIdentity() throws {
    let owner = AccountRef(id: AccountID(userID: "SYNTHETIC"), sessionGeneration: 1)
    let model = SearchModel()
    model.submit(text: "from:x -foo OR tea", filter: "list", account: owner)
    #expect(model.selection?.query.filter == "from:x -foo OR tea")
    #expect(model.selection?.query.child == "list")
  }
  @Test(arguments: ["2024-02-29", "2026-10-01"])
  func validCalendarDatesRoundTrip(_ date: String) throws {
    var d = SearchRefinement(term: "tea")
    d.sinceInput = date
    #expect(try d.query().hasSuffix("since:" + date))
  }
  @Test(arguments: [
    "0000-01-01", "2026-02-29", "2024-02-30", "2026-13-01", "2026-1-01", "10000-01-01",
  ])
  func invalidCalendarDatesAreRejected(_ date: String) {
    var d = SearchRefinement(term: "tea")
    d.sinceInput = date
    #expect(throws: SearchRefinement.Validation.invalidDates) { try d.query() }
  }
  @Test func invalidRangesAndEmptyQueriesAreRejected() {
    var d = SearchRefinement(term: "tea")
    d.sinceInput = "2026-10-20"
    d.untilInput = "2026-10-20"
    #expect(throws: SearchRefinement.Validation.invalidDates) { try d.query() }
    d.untilInput = "2026-10-19"
    #expect(throws: SearchRefinement.Validation.invalidDates) { try d.query() }
    d.since = Date(timeIntervalSince1970: .infinity)
    #expect(throws: SearchRefinement.Validation.invalidDates) { try d.query() }
    #expect(throws: SearchRefinement.Validation.empty) { try SearchRefinement().query() }
  }
}
