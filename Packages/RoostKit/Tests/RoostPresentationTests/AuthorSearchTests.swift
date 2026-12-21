import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

/// Searching one account's posts from its profile, as the search page's model sees it.
@MainActor
struct AuthorSearchTests {
  private let reader = AccountRef(id: AccountID(userID: "fixture-reader"), sessionGeneration: 1)
  private let river = SearchAuthor(username: "river_photo", name: "River", avatar: nil)!

  private func user(_ username: String?, available: Bool = true) -> UserRowModel {
    UserRowModel(
      id: UserIdentity(userID: "fixture-user"), name: "River", username: username, avatar: nil,
      bio: nil, followers: nil, following: nil, available: available)
  }

  @Test func onlyAProfileWithAUsableUsernameOffersTheSearch() {
    #expect(ProfileHeaderView.searchAuthor(for: user("river_photo")) == river)
    for invalid in [nil, "", "river photo", "river.photo", "sixteen_letters_"] {
      #expect(ProfileHeaderView.searchAuthor(for: user(invalid)) == nil)
    }
    #expect(ProfileHeaderView.searchAuthor(for: user("river_photo", available: false)) == nil)
  }

  @Test func openingAsksNothingAndEmptyKeywordsSearchAllTheAuthorsPosts() {
    let model = SearchModel(author: river)
    #expect(model.selection == nil)
    model.update(text: "", filter: nil, account: reader)
    #expect(model.selection == nil)
    model.submit(text: "  ", filter: nil, account: reader)
    #expect(model.selection?.query.filter == "from:river_photo")
    #expect(model.selection?.keywords == "")
    #expect(model.selection?.author == river)
    // Without an author, empty text is still no search.
    let plain = SearchModel()
    plain.submit(text: "  ", filter: nil, account: reader)
    #expect(plain.selection == nil)
  }

  @Test func theFieldKeepsOnlyTheKeywords() {
    let model = SearchModel(author: river)
    model.submit(text: "杭州 夜景", filter: "live", account: reader)
    let selection = model.selection
    #expect(selection?.query.filter == "from:river_photo 杭州 夜景")
    #expect(selection?.query.child == "live")
    #expect(selection?.keywords == "杭州 夜景")
    #expect(model.isSubmitted("杭州 夜景 "))
    #expect(!model.isSubmitted("杭州"))
  }

  @Test func changingKeywordsOrTypeReplacesTheSearchOnlyWhenSubmitted() {
    let model = SearchModel(author: river)
    model.submit(text: "杭州", filter: nil, account: reader)
    let first = model.selection
    model.update(text: "宁波", filter: nil, account: reader)
    #expect(model.selection == first)
    model.submit(text: "宁波", filter: nil, account: reader)
    #expect(model.selection?.query.filter == "from:river_photo 宁波")
    #expect(model.selection?.query != first?.query)
    // Each result type is its own query, under the same author and keywords.
    let top = model.selection
    model.submit(text: "宁波", filter: "image", account: reader)
    #expect(model.selection?.query.filter == top?.query.filter)
    #expect(model.selection?.query != top?.query)
  }

  @Test func removingTheAuthorKeepsTheKeywordsAndWidensTheSearch() {
    let model = SearchModel(author: river)
    model.submit(text: "杭州", filter: "video", account: reader)
    model.removeAuthor(text: "杭州", filter: "video", account: reader)
    #expect(model.author == nil)
    #expect(model.selection?.query.filter == "杭州")
    #expect(model.selection?.query.child == "video")
    #expect(model.selection?.author == nil)
    #expect(model.isSubmitted("杭州"))
  }

  @Test func removingTheAuthorWithoutKeywordsReturnsToThePageBeforeASearch() {
    let searched = SearchModel(author: river)
    searched.submit(text: "", filter: nil, account: reader)
    searched.removeAuthor(text: "", filter: nil, account: reader)
    #expect(searched.selection == nil && searched.author == nil)
    // Before any search, removing it asks nothing, even with keywords typed.
    let unsent = SearchModel(author: river)
    unsent.removeAuthor(text: "杭州", filter: nil, account: reader)
    #expect(unsent.selection == nil && unsent.author == nil)
  }

  @Test func switchingTheSignedInAccountDropsTheOldResults() {
    let model = SearchModel(author: river)
    model.submit(text: "杭州", filter: nil, account: reader)
    model.bind(reader)
    #expect(model.selection != nil)
    let next = AccountRef(id: AccountID(userID: "fixture-next"), sessionGeneration: 1)
    model.bind(next)
    #expect(model.selection == nil)
    model.submit(text: "杭州", filter: nil, account: next)
    #expect(model.selection?.query.account == next.id)
    // A new session of the same account is a different owner too.
    model.bind(AccountRef(id: next.id, sessionGeneration: 2))
    #expect(model.selection == nil)
  }

  @Test func aSearchLimitedToAnAuthorOffersOnlyPostResultTypes() {
    #expect(SearchPage.filters(author: nil) == SearchResultFilter.allCases)
    #expect(SearchPage.filters(author: river) == [.top, .latest, .photos, .videos])
    // Photos and videos stay apart rather than one media type standing for both.
    #expect(SearchResultFilter.photos.queryFilter != SearchResultFilter.videos.queryFilter)
  }

  @Test func authorSearchShowsPlaceholderBeforeSubmitNormalIdleWhenRemovedAndResultsAfterSubmit() {
    // Plain search starts on the ordinary idle page with global suggestions enabled on focus.
    let plain = SearchModel()
    #expect(
      SearchPage.content(
        unsupportedFilter: false, selection: plain.selection, author: plain.author) == .idle)
    #expect(SearchPage.showsSuggestions(focused: true, author: plain.author))
    #expect(!SearchPage.showsSuggestions(focused: false, author: plain.author))

    // Opened from a profile: before any submit, shows the author placeholder rather than Explore,
    // Discover or recent searches, even while typing keywords.
    let model = SearchModel(author: river)
    #expect(
      SearchPage.content(
        unsupportedFilter: false, selection: model.selection, author: model.author) == .authorIdle)
    #expect(!SearchPage.showsSuggestions(focused: true, author: model.author))
    model.update(text: "杭州", filter: nil, account: reader)
    #expect(
      SearchPage.content(
        unsupportedFilter: false, selection: model.selection, author: model.author) == .authorIdle)

    // Removing the author before submit restores the ordinary idle page and global suggestions.
    model.removeAuthor(text: "杭州", filter: nil, account: reader)
    #expect(
      SearchPage.content(
        unsupportedFilter: false, selection: model.selection, author: model.author) == .idle)
    #expect(SearchPage.showsSuggestions(focused: true, author: model.author))

    // Submitting with an author moves to the results page; removing the author after an
    // empty-keyword ("Show all posts") search returns to the ordinary idle page.
    let active = SearchModel(author: river)
    active.submit(text: "杭州", filter: nil, account: reader)
    #expect(
      SearchPage.content(
        unsupportedFilter: false, selection: active.selection, author: active.author) == .results)
    active.removeAuthor(text: "杭州", filter: nil, account: reader)
    #expect(
      SearchPage.content(
        unsupportedFilter: false, selection: active.selection, author: active.author) == .results)

    let allPosts = SearchModel(author: river)
    allPosts.submit(text: "", filter: nil, account: reader)
    #expect(
      SearchPage.content(
        unsupportedFilter: false, selection: allPosts.selection, author: allPosts.author)
        == .results)
    allPosts.removeAuthor(text: "", filter: nil, account: reader)
    #expect(
      SearchPage.content(
        unsupportedFilter: false, selection: allPosts.selection, author: allPosts.author) == .idle)

    // An unsupported filter takes precedence even when an author is set.
    #expect(
      SearchPage.content(unsupportedFilter: true, selection: nil, author: river) == .unsupported)
  }
}
