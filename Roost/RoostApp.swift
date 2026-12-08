import AppIntents
import RoostComposition
import RoostDomain
import RoostUI
import SwiftUI

#if DEBUG
  import RoostSynthetic
#endif

@main
struct RoostApp: App {
  @State private var openingRequests: AppOpeningRequests
  init() {
    #if DEBUG
      // SwiftUI reports a ForEach slow path (subsystem com.apple.SwiftUI, category
      // "Invalid Configuration") and failed view reuse (category "GraphReuse").
      UserDefaults.standard.register(defaults: [
        "LogForEachSlowPath": true, "com.apple.SwiftUI.GraphReuseLogging": true,
      ])
    #endif
    let requests = AppOpeningRequests()
    _openingRequests = State(initialValue: requests)
    // App Intents exempts `shared` from isolation checking; registration happens once, here, on
    // the main actor before any intent can run.
    unsafe AppDependencyManager.shared.add(dependency: requests)
  }
  #if DEBUG
    @State private var model: ApplicationModel = DevelopmentBootstrap.application()
  #else
    @State private var model = ApplicationModel()
  #endif

  var body: some Scene {
    let model = self.model
    // Post windows open a main window by this identifier when a shortcut arrives with no main
    // window open.
    WindowGroup(id: AppOpeningRequests.mainWindowID) {
      rootView(model: model)
        .transformEnvironment(\.readingDiagnostics) { $0.appOpeningRequests = openingRequests }
        .task { model.startTelemetry() }
    }
    WindowGroup("Post", id: PostWindowRoute.windowID, for: PostWindowRoute.self) { destination in
      postWindowView(model: model, postWindow: destination.wrappedValue)
        .transformEnvironment(\.readingDiagnostics) { $0.appOpeningRequests = openingRequests }
        .task { model.startTelemetry() }
    }
  }
  @ViewBuilder private func rootView(model: ApplicationModel)
    -> some View
  {
    #if DEBUG
      DevelopmentBootstrap.rootView(model: model)
    #else
      RoostRootView(model: model)
    #endif
  }
  @ViewBuilder private func postWindowView(model: ApplicationModel, postWindow: PostWindowRoute?)
    -> some View
  {
    #if DEBUG
      DevelopmentBootstrap.rootView(model: model, postWindow: postWindow)
    #else
      RoostRootView(model: model, postWindow: postWindow)
    #endif
  }
}
