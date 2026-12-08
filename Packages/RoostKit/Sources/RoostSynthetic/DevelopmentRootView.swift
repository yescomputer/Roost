#if DEBUG && canImport(UIKit)
  public import SwiftUI
  public import RoostComposition
  import RoostUI
  public import RoostDomain

  public struct DevelopmentRootView: View {
    let model: ApplicationModel
    let configuration: LaunchConfiguration
    let postWindow: PostWindowRoute?
    let isPostWindow: Bool
    public init(model: ApplicationModel, configuration: LaunchConfiguration) {
      self.model = model
      self.configuration = configuration
      postWindow = nil
      isPostWindow = false
    }
    public init(
      model: ApplicationModel, configuration: LaunchConfiguration, postWindow: PostWindowRoute?
    ) {
      self.model = model
      self.configuration = configuration
      self.postWindow = postWindow
      isPostWindow = true
    }
    public var body: some View {
      Group {
        if isPostWindow {
          RoostRootView(model: model, postWindow: postWindow)
        } else {
          RoostRootView(model: model)
        }
      }
      .transformEnvironment(\.readingDiagnostics) {
        $0.revealsMediaWarningForDebug = configuration.revealMediaWarning
        $0.syntheticListBannerPhoto =
          configuration.syntheticTimelines ? SyntheticBannerPhoto.bytes : nil
      }
    }
  }
#endif
