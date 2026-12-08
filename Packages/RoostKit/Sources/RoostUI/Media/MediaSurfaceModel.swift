import Foundation
import Observation
import RoostApplication
import RoostDomain
import RoostIdentity

@MainActor @Observable final class MediaSurfaceModel {
  private(set) var access: MediaAccess?
  private var generation = UUID()
  @ObservationIgnored private var watched: (appearance: PostAppearance, owner: AccountRef)?
  @ObservationIgnored private var work: Task<Void, Never>?
  func stop() {
    generation = UUID()
    work?.cancel()
    work = nil
    access = nil
    watched = nil
  }
  func watch(post: PostIdentity, owner: AccountRef, validator: MediaAccessValidator) async {
    await watch(appearance: PostAppearance(post: post), owner: owner, validator: validator)
  }
  func watch(appearance: PostAppearance, owner: AccountRef, validator: MediaAccessValidator) async {
    // Watching the same post again (after the system player's full screen uncovers the
    // gallery) keeps the last answer until the new one arrives, instead of briefly closing.
    if let watched, watched.appearance == appearance, watched.owner == owner {
      generation = UUID()
      work?.cancel()
      work = nil
    } else {
      stop()
    }
    watched = (appearance, owner)
    let token = generation
    let job = Task { [weak self] in
      guard let self else { return }
      await self.run(appearance: appearance, owner: owner, validator: validator, token: token)
    }
    work = job
    await withTaskCancellationHandler {
      await job.value
    } onCancel: {
      job.cancel()
    }
    if generation == token { work = nil }
  }
  private func run(
    appearance: PostAppearance, owner: AccountRef, validator: MediaAccessValidator, token: UUID
  ) async {
    do {
      let stream = try await validator.observe(appearance, owner: owner)
      for await value in stream {
        guard token == generation, !Task.isCancelled else { return }
        access = value
      }
    } catch is OwnershipError {
      guard token == generation, !Task.isCancelled else { return }
      access = MediaAccess(warning: nil, isRevealed: false, available: false)
    } catch {
      // A failed read confirms nothing: the last answer, or the opening one, stays.
    }
  }
}
