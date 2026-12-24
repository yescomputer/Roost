import RoostDomain
import RoostIdentity
import RoostPlatform
import SwiftUI

#if os(iOS)
  /// The account's lists in two sections, as its Communities are: the lists it made or
  /// follows, and the lists others put it on. Each visited section keeps its own page.
  /// Discovering lists and creating one are the page's own actions.
  struct ListDirectoryPage: View {
    private enum Section: String, Hashable { case yours, memberships }
    let owner: AccountRef
    let reading: ReadingServices
    let collections: CollectionServices
    @State private var creating = false
    @State private var section = Section.yours
    @State private var visited: Set<Section> = [.yours]
    @Environment(\.openRoute) private var openRoute
    @Environment(\.timelinePageVisible) private var active
    var body: some View {
      ZStack {
        ForEach(Array(visited).sorted { $0.rawValue > $1.rawValue }, id: \.self) { shown in
          page(shown)
            .environment(\.timelinePageVisible, active && section == shown)
            .opacity(section == shown ? 1 : 0)
            .allowsHitTesting(section == shown)
            .accessibilityHidden(section != shown)
        }
      }
      .pageSegments {
        Picker("Lists", selection: $section) {
          Text("Your lists").tag(Section.yours)
          Text("Lists you’re on").tag(Section.memberships)
        }
        .categoryPickerStyle().readingColumn()
        .accessibilityIdentifier("lists-section")
      }
      .stackedTimelineNavigation(query: query(for: section), account: owner)
      .navigationTitle("Lists")
      .toolbar {
        ToolbarItem(placement: .primaryAction) {
          // A word, not a magnifying glass: Search has that symbol in the tab bar below.
          Button("Discover") { openRoute?.open(.listDiscovery) }
            .secondaryToolbarTool()
            .accessibilityLabel(Text("Discover lists"))
            .accessibilityIdentifier("lists-discover")
        }
        if collections.listManagement.available {
          ToolbarItem(placement: .primaryAction) {
            Button {
              creating = true
            } label: {
              Label("Create list", systemImage: "plus")
            }
            .accessibilityIdentifier("list-create-open")
            .disabled(collections.listManagement.busy)
          }
        }
      }
      .onChange(of: section, initial: true) { visited.insert(section) }
      .sheet(isPresented: $creating) {
        ListEditorView(owner: owner, list: nil, manager: collections.listManagement) {
          openRoute?.open(.list($0.id))
        }
      }
    }

    private func query(for section: Section) -> QueryIdentity {
      switch section {
      case .yours:
        QueryIdentity(account: owner.id, timeline: .lists)
      case .memberships:
        QueryIdentity(
          account: owner.id, timeline: .userLists, owner: owner.id.userID,
          child: UserListDirectory.memberships.rawValue)
      }
    }

    private func page(_ section: Section) -> TimelinePageView {
      switch section {
      case .yours:
        TimelinePageView(
          query: query(for: .yours), account: owner,
          reader: reading.reader, images: reading.images,
          environment: reading.network.environment, seen: reading.seen
        )
        .ownsNavigationChrome(false)
        .listCreationAction(
          disabled: collections.listManagement.busy,
          collections.listManagement.available ? { creating = true } : nil
        )
      case .memberships:
        TimelinePageView(
          query: query(for: .memberships),
          account: owner, reader: reading.reader, images: reading.images,
          environment: reading.network.environment, seen: reading.seen
        )
        .ownsNavigationChrome(false)
      }
    }
  }
#endif
