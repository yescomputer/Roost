import AppIntents
import RoostDomain
import RoostUI

struct PostIntent: AppIntent {
  static let title = LocalizedStringResource("Compose in Roost")
  static let description = IntentDescription(
    "Open Roost’s editor with text you can review and send.")
  static let openAppWhenRun = true
  @available(iOS 26.0, *) static var supportedModes: IntentModes { .foreground }
  @Parameter(title: "Post content", inputConnectionBehavior: .connectToPreviousIntentResult)
  var content: String?
  static var parameterSummary: some ParameterSummary {
    Summary("Compose \(\.$content) in Roost")
  }
  @Dependency private var requests: AppOpeningRequests
  init() {}
  @MainActor init(requests: AppOpeningRequests, content: String? = nil) {
    self.content = content
    self.requests = requests
  }
  @MainActor func perform() async throws -> some IntentResult {
    try requests.submit(.compose(content ?? ""))
    return .result()
  }
}
enum RoostIntentTab: String, AppEnum {
  case home, search, notifications, bookmarks, lists, communities, drafts, history, likes
  static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Roost tab")
  static var caseDisplayRepresentations: [Self: DisplayRepresentation] {
    [
      .home: DisplayRepresentation(title: "Home"),
      .search: DisplayRepresentation(title: "Search"),
      .notifications: DisplayRepresentation(title: "Notifications"),
      .bookmarks: DisplayRepresentation(title: "Bookmarks"),
      .lists: DisplayRepresentation(title: "Lists"),
      .communities: DisplayRepresentation(title: "Communities"),
      .drafts: DisplayRepresentation(title: "Drafts"),
      .history: DisplayRepresentation(title: "History"),
      .likes: DisplayRepresentation(title: "Likes"),
    ]
  }
  var appTab: AppTab {
    switch self {
    case .home: .home
    case .search: .search
    case .notifications: .notifications
    case .bookmarks: .bookmarks
    case .lists: .lists
    case .communities: .communities
    case .drafts: .drafts
    case .history: .history
    case .likes: .likes
    }
  }
}
struct TabIntent: AppIntent {
  static let title = LocalizedStringResource("Open a Roost tab")
  static let description = IntentDescription("Open the Roost tab you choose.")
  static let openAppWhenRun = true
  @available(iOS 26.0, *) static var supportedModes: IntentModes { .foreground }
  @Parameter(title: "Selected tab") var tab: RoostIntentTab
  static var parameterSummary: some ParameterSummary {
    Summary("Open \(\.$tab)")
  }
  @Dependency private var requests: AppOpeningRequests
  init() {}
  @MainActor init(requests: AppOpeningRequests, tab: RoostIntentTab) {
    self.tab = tab
    self.requests = requests
  }
  @MainActor func perform() async throws -> some IntentResult {
    try requests.submit(.tab(tab.appTab))
    return .result()
  }
}
/// Siri, Spotlight and the Action button offer these without setup. Spoken phrases are a
/// published contract: add new ones rather than renaming or removing shipped ones.
struct RoostShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: PostIntent(),
      phrases: [
        "Compose in \(.applicationName)",
        "Write a post in \(.applicationName)",
      ],
      shortTitle: "Compose in Roost",
      systemImageName: "square.and.pencil")
    AppShortcut(
      intent: TabIntent(),
      phrases: [
        "Open \(\.$tab) in \(.applicationName)",
        "Open a tab in \(.applicationName)",
      ],
      shortTitle: "Open a Roost tab",
      systemImageName: "rectangle.stack")
  }
}
