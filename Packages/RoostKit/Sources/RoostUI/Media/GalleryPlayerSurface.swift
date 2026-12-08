#if os(iOS)
  import AVKit
  import Foundation
  import SwiftUI
  import UIKit

  /// UIKit owns the transport controls and PiP presentation; the gallery owns its lifetime.
  @MainActor struct GalleryPlayerSurface: UIViewControllerRepresentable {
    let model: GalleryPlaybackModel

    func makeCoordinator() -> Coordinator {
      Coordinator(model: model, token: model.generation)
    }
    func makeUIViewController(context: Context) -> AVPlayerViewController {
      let controller = AVPlayerViewController()
      controller.delegate = context.coordinator
      controller.showsPlaybackControls = true
      controller.videoGravity = .resizeAspect
      controller.canStartPictureInPictureAutomaticallyFromInline = false
      controller.player = model.player
      controller.allowsPictureInPicturePlayback = model.allowsPictureInPicture
      context.coordinator.observe(controller)
      #if DEBUG
        if model.debugProbeSink.gallery != nil {
          Task { @MainActor [weak controller] in
            let token = model.generation
            for sample in 1...15 {
              do { try await Task.sleep(for: .seconds(1)) } catch { return }
              guard let controller, model.generation == token,
                controller.player != nil, controller.player === model.player,
                controller.viewIfLoaded?.window != nil
              else { return }
              model.runtimeEvidence(
                "surface-sample",
                fields: [
                  "sample": String(sample),
                  "samePlayer": String(controller.player === model.player),
                  "ready": String(controller.isReadyForDisplay),
                  "attached": String(controller.viewIfLoaded?.window != nil),
                  "bounds": String(describing: controller.view.bounds),
                  "windowFrame": String(
                    describing:
                      controller.view.convert(controller.view.bounds, to: controller.view.window)),
                  "videoBounds": String(describing: controller.videoBounds),
                  "publicPiPSupported": String(
                    AVPictureInPictureController.isPictureInPictureSupported()),
                ])
            }
          }
        }
      #endif
      return controller
    }
    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
      // A new session receives a new coordinator through the gallery's generation identity.
      guard context.coordinator.token == model.generation else {
        controller.player = nil
        controller.allowsPictureInPicturePlayback = false
        return
      }
      controller.player = model.player
      controller.allowsPictureInPicturePlayback = model.allowsPictureInPicture
    }
    static func dismantleUIViewController(
      _ controller: AVPlayerViewController, coordinator: Coordinator
    ) {
      coordinator.invalidate()
      controller.delegate = nil
      controller.allowsPictureInPicturePlayback = false
      controller.player = nil
      coordinator.model.stop(ifGeneration: coordinator.token)
    }

    @MainActor final class Coordinator: NSObject, AVPlayerViewControllerDelegate {
      let model: GalleryPlaybackModel
      let token: UUID
      private var observation: NSKeyValueObservation?
      private var active = true
      private var restoreTasks: [UUID: Task<Void, Never>] = [:]
      func observe(_ controller: AVPlayerViewController) {
        observation = controller.observe(\.isReadyForDisplay, options: [.initial, .new]) {
          [weak self] controller, _ in
          Task { @MainActor [weak self, weak controller] in
            guard let self, self.active, let controller, controller.player === self.model.player
            else { return }
            self.model.readyForDisplay(controller.isReadyForDisplay, generation: self.token)
          }
        }
      }
      func invalidate() {
        active = false
        observation?.invalidate()
        observation = nil
        for task in restoreTasks.values { task.cancel() }
        restoreTasks.removeAll()
      }
      init(model: GalleryPlaybackModel, token: UUID) {
        self.model = model
        self.token = token
      }
      func playerViewController(
        _ playerViewController: AVPlayerViewController,
        willBeginFullScreenPresentationWithAnimationCoordinator coordinator:
          any UIViewControllerTransitionCoordinator
      ) {
        model.nativeFullScreenChanged(true, generation: token)
        coordinator.animate(alongsideTransition: nil) { [model, token] context in
          if context.isCancelled { model.nativeFullScreenChanged(false, generation: token) }
        }
      }
      func playerViewController(
        _ playerViewController: AVPlayerViewController,
        willEndFullScreenPresentationWithAnimationCoordinator coordinator:
          any UIViewControllerTransitionCoordinator
      ) {
        coordinator.animate(alongsideTransition: nil) { [model, token] context in
          if !context.isCancelled { model.nativeFullScreenChanged(false, generation: token) }
        }
      }
      func playerViewControllerShouldAutomaticallyDismissAtPictureInPictureStart(
        _ playerViewController: AVPlayerViewController
      ) -> Bool { false }
      func playerViewControllerWillStartPictureInPicture(
        _ playerViewController: AVPlayerViewController
      ) { model.onPipWillStart(token) }
      func playerViewControllerDidStartPictureInPicture(
        _ playerViewController: AVPlayerViewController
      ) { model.onPipDidStart(token) }
      func playerViewController(
        _ playerViewController: AVPlayerViewController,
        failedToStartPictureInPictureWithError error: any Error
      ) { model.onPipFailed(token) }
      func playerViewControllerWillStopPictureInPicture(
        _ playerViewController: AVPlayerViewController
      ) { model.onPipWillStop(token) }
      func playerViewControllerDidStopPictureInPicture(
        _ playerViewController: AVPlayerViewController
      ) { model.onPipDidStop(token) }
      func playerViewController(
        _ playerViewController: AVPlayerViewController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler:
          @escaping (Bool) -> Void
      ) {
        let requestID = UUID()
        let model = model
        let token = token
        restoreTasks[requestID] = Task { @MainActor [weak self, weak playerViewController] in
          let restored = await model.restoreWhenReady(
            token,
            attached: {
              guard let self, let controller = playerViewController,
                controller.delegate === self,
                let window = controller.viewIfLoaded?.window,
                !window.isHidden
              else { return false }
              return true
            })
          // Cancellation must also complete the system's request exactly once.
          completionHandler(restored)
          self?.restoreTasks.removeValue(forKey: requestID)
        }
      }
    }
  }
#endif
