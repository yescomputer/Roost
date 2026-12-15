#if DEBUG && canImport(UIKit)
  public import RoostComposition
  public import RoostDomain
  public enum DevelopmentBootstrap {
    private static let launch = LaunchConfiguration(arguments: DevelopmentLaunchArguments.current)
    public static func application() -> ApplicationModel {
      if launch.has("--roost-frame-probe") { FramePacingProbe.start() }
      if launch.scrollBenchProfile { ScrollBenchmarkLaunchDriver.start() }
      return ApplicationModel(configuration: DevelopmentRuntime(launch: launch).configuration())
    }
    public static func rootView(model: ApplicationModel) -> DevelopmentRootView {
      DevelopmentRootView(model: model, configuration: launch)
    }
    public static func rootView(model: ApplicationModel, postWindow: PostWindowRoute?)
      -> DevelopmentRootView
    {
      DevelopmentRootView(model: model, configuration: launch, postWindow: postWindow)
    }
  }
#endif
