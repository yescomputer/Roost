import SwiftUI

/// The search of a community's or the bookmarks' loaded posts, with the note on what it covers
/// while it is in use.
struct LoadedPostSearchBar: View {
  let model: TimelinePageModel
  let bookmarks: Bool
  let placeholder: String
  let scope: String
  let focus: FocusState<Bool>.Binding

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      CapsuleSearchField(
        Text(placeholder),
        text: Binding(get: { model.localSearchText }, set: { model.searchLoadedPosts($0) }),
        focus: focus,
        fieldIdentifier: bookmarks ? "bookmark-search-field" : "community-search-field",
        clearIdentifier: bookmarks ? "bookmark-search-clear" : "community-search-clear",
        submit: { focus.wrappedValue = false },
        clear: {
          focus.wrappedValue = false
          model.searchLoadedPosts("")
        })
      if bookmarks || focus.wrappedValue || model.isSearchingLoadedPosts {
        Text(scope).font(.caption).foregroundStyle(.secondary)
          .accessibilityIdentifier(bookmarks ? "bookmark-search-scope" : "community-search-scope")
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    // Bookmarks show it as a bar the rows scroll under, so it takes their inset and a bar
    // behind it; a community's sits in its header row, already inside the page inset.
    .padding(.horizontal, bookmarks ? ReadingStyle.pageInset : 0)
    .padding(.vertical, 8)
    .background { if bookmarks { Rectangle().fill(.bar) } }
  }
}
