#if DEBUG && canImport(UIKit)
  import Foundation
  import RoostDomain
  import RoostPlatform
  import RoostComposition
  import RoostUI

  extension DevelopmentRuntime {
    func runStartupProbes(reading: ReadingEnvironment, service: AccountService) async {
      let arguments = launch.arguments
      if let accountID = launch.syntheticSignedInAccountID,
        launch.testRunID != nil,
        launch.usesSyntheticLogin && launch.syntheticTimelines,
        service.current?.accounts.isEmpty ?? true,
        let buildCandidate = DevelopmentRuntimeObservations.makeLoginConfiguration(launch)
          .localLoginCandidate,
        let lease = try? await service.beginLogin(),
        let candidate = try? buildCandidate(accountID)
      {
        try? await service.completeLogin(candidate, lease: lease)
      }
      if arguments.contains("--roost-local-media-draft") {
        guard let id = DebugMediaDraftImporter.identifier(arguments: arguments),
          launch.testRunID != nil,
          launch.usesSyntheticLogin && launch.syntheticTimelines,
          let current = service.current,
          let owner = current.accounts.first(where: { $0.id == current.activeAccount })?.reference
        else { return }
        _ = try? await DebugMediaDraftImporter(
          root: URL.documentsDirectory.appendingPathComponent("roost-media-drafts")
        ).importDraft(
          id: id, owner: owner, drafts: reading.drafts.store,
          attachments: reading.drafts.attachments)
      }
    }
  }
#endif
