import Foundation
import RoostAppleBridges
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostShare
import RoostUI

/// Builds the media saver and its platform adapters on first use, when a save or share starts.
@MainActor final class SharedMediaSavingResources {
  let validator: MediaAccessValidator
  private let make: @MainActor () -> MediaSaver
  private var created: MediaSaver?

  init(validator: MediaAccessValidator, make: @escaping @MainActor () -> MediaSaver) {
    self.validator = validator
    self.make = make
  }

  var saver: MediaSaver {
    if let created { return created }
    let saver = make()
    created = saver
    return saver
  }

  func makeServices(owner: AccountRef?) -> MediaSavingServices {
    MediaSavingServices(
      resolveSaver: { self.saver }, operations: MediaOperations(owner: owner),
      validator: validator)
  }
}

extension ReadingAssemblyCore {
  func makeSharedMediaSaving() -> SharedMediaSavingResources {
    // Nothing is being saved at launch, so whatever an interrupted save left is removed.
    let saves =
      options.mediaSaveDirectory
      ?? FileManager.default.temporaryDirectory.appendingPathComponent(
        "Roost-media-save", isDirectory: true)
    try? FileManager.default.removeItem(at: saves)
    return SharedMediaSavingResources(validator: mediaAccess) { [self] in
      let adapters = backend.makeMediaSavingAdapters(context: backendContext)
      let mediaSaver = MediaSaver(
        downloader: adapters.files, library: adapters.photos, directory: saves,
        validateAppearance: { [mediaAccess] media, appearance, owner in
          try await mediaAccess.download(media, appearance: appearance, owner: owner)
        },
        validateOwner: { [service] owner in
          try await service.validateImageAccess(owner)
        })
      constructed(.mediaSaving)
      return mediaSaver
    }
  }
}
