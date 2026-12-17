import Foundation
import Observation
import RoostAppleBridges
import RoostDomain
import RoostIdentity
import RoostPlatform
import SwiftUI

@MainActor @Observable final class MediaShareModel {
  private(set) var file: PreparedMediaFile?
  private(set) var preparing = false
  private(set) var failure: MediaSaveFailure?
  @ObservationIgnored private var work: Task<Void, Never>?
  @ObservationIgnored private var token = UUID()
  func prepare(
    _ media: Media, owner: AccountRef, post: PostIdentity? = nil, appearance: PostAppearance? = nil,
    saver: MediaSaver,
    reportFailure: (@MainActor () -> Bool)? = nil,
    valid: @escaping @MainActor () -> Bool
  ) {
    guard !preparing, file == nil else { return }
    preparing = true
    failure = nil
    let attempt = UUID()
    token = attempt
    work = Task { [weak self] in
      do {
        let prepared = try await saver.prepare(
          media, owner: owner, post: post, appearance: appearance)
        guard let self, self.token == attempt else {
          prepared.close()
          return
        }
        guard !Task.isCancelled, valid() else {
          prepared.close()
          self.preparing = false
          self.work = nil
          return
        }
        self.file = prepared
        self.preparing = false
        self.work = nil
      } catch {
        guard let self, self.token == attempt else { return }
        self.preparing = false
        self.work = nil
        if !(error is CancellationError), (reportFailure ?? valid)() {
          self.failure = (error as? MediaSaveFailure) ?? .downloadFailed
        }
      }
    }
  }
  func cancel() {
    token = UUID()
    work?.cancel()
    work = nil
    preparing = false
    failure = nil
    // A presented activity holds its own lease until completion/dismantle. An unpresented
    // file is released here; the lease's deinit removes it.
    file = nil
  }
  /// The reader closed the failure's notice.
  func clearFailure() { failure = nil }
  func finished() {
    file?.close()
    file = nil
  }
  deinit { work?.cancel() }
}

#if canImport(UIKit)
  import UIKit
  struct MediaFileShareSheet: UIViewControllerRepresentable {
    let file: PreparedMediaFile
    let finished: @MainActor @Sendable () -> Void
    final class Coordinator {
      let file: PreparedMediaFile
      init(_ file: PreparedMediaFile) { self.file = file }
    }
    func makeCoordinator() -> Coordinator { Coordinator(file) }
    func makeUIViewController(context: Context) -> UIActivityViewController {
      let controller = UIActivityViewController(
        activityItems: [file.url], applicationActivities: nil)
      controller.completionWithItemsHandler = { [file] _, _, _, _ in
        file.close()
        Task { @MainActor in finished() }
      }
      return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
    static func dismantleUIViewController(
      _ controller: UIActivityViewController, coordinator: Coordinator
    ) {
      coordinator.file.close()
    }
  }
#else
  struct MediaFileShareSheet: View {
    let file: PreparedMediaFile
    let finished: @MainActor @Sendable () -> Void
    var body: some View { ShareLink("Share…", item: file.url) }
  }
#endif
