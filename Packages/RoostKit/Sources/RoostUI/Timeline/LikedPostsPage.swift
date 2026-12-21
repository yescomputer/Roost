import RoostDomain
import RoostIdentity
import SwiftUI

/// The account's liked posts. Its field and attachment menu filter only the posts it has
/// loaded, as the bookmarks' do; X has no search of liked posts.
struct LikedPostsPage: View {
  let account: AccountRef
  let reading: ReadingServices
  @FocusState private var searchFocused: Bool
  @State private var text = ""
  @State private var media = LoadedPostMedia.all
  @State private var model = TimelinePageModel()

  var body: some View {
    TimelinePageView(
      query: QueryIdentity(account: account.id, timeline: .likes, owner: account.id.userID),
      account: account, reader: reading.reader, images: reading.images,
      environment: reading.network.environment, seen: reading.seen, model: model,
      showsLoadedSearch: false
    )
    .pageStatusBars(edge: .top) {
      LoadedPostMediaStatusBar(media: media) { media = .all }
    }
    .searchable(text: $text, prompt: Text("Search loaded liked posts"))
    .searchFocused($searchFocused)
    .onSubmit(of: .search) { searchFocused = false }
    .onChange(of: text) { filter() }
    .onChange(of: media) { filter() }
    // A page that opens again starts without a filter; the one chosen here still applies.
    .onChange(of: model.phase) { filter() }
    .toolbar {
      ToolbarItem(placement: .primaryAction) { LoadedPostFilterMenu(media: $media) }
    }
    .onChange(of: account) {
      text = ""
      media = .all
      model.stop()
      model = TimelinePageModel()
    }
  }

  private func filter() {
    model.filterLoadedPosts(LoadedPostFilter(text: text, media: media))
  }
}
