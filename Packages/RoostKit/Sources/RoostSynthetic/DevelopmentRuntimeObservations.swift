#if DEBUG && canImport(UIKit)
  import RoostAppleBridges
  import Foundation
  import RoostCredentials
  import RoostIdentity
  import RoostPlatform
  import RoostComposition
  import RoostUI

  @MainActor enum DevelopmentRuntimeObservations {
    static func makeProbeSink(_ launch: LaunchConfiguration) -> DebugProbeSink {
      DebugProbeSink(
        gallery: GalleryRuntimeEvidence.enabled ? { GalleryRuntimeEvidence.record($0) } : nil,
        scroll: TimelineScrollRuntimeEvidence.isEnabled(arguments: launch.arguments)
          ? { TimelineScrollRuntimeEvidence.record($0) } : nil,
        postImage: (launch.syntheticTimelines && launch.usesSyntheticLogin
          && PostImageRuntimeEvidence.isEnabled(arguments: launch.arguments))
          ? { PostImageRuntimeEvidence.record($0) } : nil,
        playbackURL: (launch.syntheticTimelines && launch.usesSyntheticLogin
          && launch.has("--roost-synthetic-media-collection"))
          ? { url in
            guard url.host == "roost-synthetic.invalid", url.pathExtension == "mp4" else {
              return nil
            }
            if launch.has("--roost-synthetic-gallery-pixels") {
              return SyntheticGalleryVideo.local(for: url)
            }
            let local = URL.documentsDirectory.appendingPathComponent(
              "roost-media-fixture/video.mp4")
            guard let size = try? local.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 24, size <= 1_048_576
            else { return nil }
            return local
          } : nil
      )
    }

    static func makeLoginConfiguration(_ launch: LaunchConfiguration)
      -> CompositionDebugLoginConfiguration
    {
      var config = CompositionDebugLoginConfiguration()
      if let port = LocalTLSValidation.port(for: .login, arguments: launch.arguments) {
        config.localLoginController = {
          WebLoginController(contextID: $0, tlsValidationPort: port)
        }
      }
      if launch.usesSyntheticLogin {
        config.localLoginAccountIDs = ["100001", "100002"]
        config.localLoginCandidate = { id in
          let profile = try BrowserProfile(
            userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime)
          guard let url = URL(string: "https://x.com/home") else {
            throw AccountServiceError.notReady
          }
          return try WebIdentity.candidate(
            cookies: [
              CookieRecord(name: "auth_token", value: "SYNTHETIC", domain: ".x.com"),
              CookieRecord(name: "ct0", value: "SYNTHETIC-CSRF", domain: ".x.com"),
              CookieRecord(name: "twid", value: "u=" + id, domain: ".x.com"),
            ], profile: profile, at: url)
        }
      }
      return config
    }
  }
#endif
