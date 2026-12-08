#if DEBUG && canImport(UIKit)
  import CoreGraphics
  import Foundation
  import RoostDomain
  @testable import RoostUI
  import RoostIdentity
  import RoostMedia
  import RoostPersistence
  import RoostText
  import SwiftUI

  /// Preview images are generated in memory; no account, disk, Photos or network is used.
  private actor UXPreviewImages: ImageLoading {
    func validateAccess(_ access: ImageAccess) {}
    func preview(_ request: ImageRequest) throws -> LoadedImage? { try image(request) }
    func load(_ request: ImageRequest) throws -> LoadedImage { try image(request) }
    private func image(_ request: ImageRequest) throws -> LoadedImage {
      guard
        let context = unsafe CGContext(
          data: nil, width: 128, height: 96, bitsPerComponent: 8,
          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { throw ImageLoadError.invalidRequest }
      context.setFillColor(CGColor(red: 0.1, green: 0.4, blue: 0.9, alpha: 1))
      context.fill(CGRect(x: 0, y: 0, width: 128, height: 96))
      context.setFillColor(CGColor(red: 0.95, green: 0.65, blue: 0.2, alpha: 1))
      context.fill(CGRect(x: 8, y: 8, width: 40, height: 80))
      context.setFillColor(CGColor(red: 0.2, green: 0.8, blue: 0.5, alpha: 1))
      context.fill(CGRect(x: 80, y: 8, width: 40, height: 80))
      guard let pixels = context.makeImage() else { throw ImageLoadError.invalidRequest }
      return LoadedImage(
        decoded: try DecodedImage(
          image: pixels, sourceWidth: 128, sourceHeight: 96,
          requestedMaximumDimension: request.maximumDimension),
        candidate: ImageCandidate(
          url: URL(string: "https://example.invalid/preview.png")!, quality: nil), source: .memory)
    }
  }
  private enum UXPreviewData {
    static let owner = AccountRef(id: AccountID(userID: "preview-account"), sessionGeneration: 1)
    static let environment = MediaEnvironment(
      isExpensive: false, isConstrained: false, isLowPower: false)
    static let images = UXPreviewImages()
    static let author = UserRowModel(
      id: UserIdentity(userID: "preview-author"), name: "River Chen",
      username: "river", avatar: nil,
      bio: "Reading, walking and making things. @reader https://example.invalid",
      followers: 1234, following: 56, available: true)
    static let photo = Media(
      id: .remote("preview-photo"), kind: .image,
      previewURL: URL(string: "https://example.invalid/preview.png"), alt: "Three colored panels",
      width: 128, height: 96, durationMilliseconds: nil, variants: [])
    static var post: PostRowModel {
      PostRowModel(
        id: PostIdentity(postID: "preview-post"), owner: owner, revision: 1, author: author,
        text: AttributedString(
          "A quiet afternoon by the water.\n"
            + String(repeating: "There is always something new to notice. ", count: 12)),
        createdAt: Date(timeIntervalSince1970: 1_791_158_400),
        counts: [.likes: 42, .reposts: 3, .replies: 5],
        media: [photo], quote: nil, repostedBy: nil, article: nil, available: true)
    }
  }

  #Preview("Post — Light") {
    NavigationStack {
      ScrollView {
        TimelinePostView(
          post: UXPreviewData.post, images: UXPreviewData.images,
          environment: UXPreviewData.environment, openMedia: { _, _ in }
        ).padding()
      }.navigationTitle("Post")
    }
  }
  #Preview("Post — Dark") {
    NavigationStack {
      ScrollView {
        TimelinePostView(
          post: UXPreviewData.post, images: UXPreviewData.images,
          environment: UXPreviewData.environment, expanded: true, openMedia: { _, _ in }
        ).padding()
      }.navigationTitle("Post")
    }.preferredColorScheme(.dark)
  }
  #Preview("Profile — Largest text") {
    ScrollView {
      ProfileHeaderView(
        user: UXPreviewData.author, images: UXPreviewData.images,
        environment: UXPreviewData.environment, owner: UXPreviewData.owner
      ).padding()
    }.environment(\.dynamicTypeSize, .accessibility5)
  }
  #Preview("Gallery — Zoom and pan") {
    MediaGalleryView(
      item: GalleryItem(media: UXPreviewData.photo, owner: UXPreviewData.owner),
      images: UXPreviewData.images, environment: UXPreviewData.environment)
  }
  #Preview("Composer — Native editing") {
    @Previewable @State var text = ""
    @Previewable @State var selection = TextOffsets(0, 0)
    @Previewable @State var composing = false
    NavigationStack {
      ComposerTextEditor(text: $text, selection: $selection, isComposing: $composing)
        .padding().navigationTitle("New post")
    }
  }
  #Preview("Notice — Largest text") {
    FeedbackBanner(
      message: String(localized: "The like couldn't be updated."),
      action: .init(title: "Check and Retry", perform: {}), dismiss: {}
    ).environment(\.dynamicTypeSize, .accessibility5)
  }
  private nonisolated struct UXPreviewPreferences: PreferenceStoring {
    func synchronize(_ owner: AccountRef) async {}
    func read(_ scope: PreferenceScope, owner: AccountRef?) async throws -> PreferenceSnapshot {
      PreferenceSnapshot(scope: scope, values: [:])
    }
    func write(
      _ value: String, key: RoostDomain.PreferenceKey, scope: PreferenceScope, owner: AccountRef?
    ) async throws -> PreferenceSnapshot {
      PreferenceSnapshot(scope: scope, values: [key: value])
    }
  }
  private nonisolated struct UXPreviewUpdateChecker: AppUpdateChecking {
    func checkForUpdate(currentVersion: String) async -> AppUpdateCheckOutcome {
      .upToDate(currentVersion: currentVersion)
    }
  }
  #Preview("About") {
    NavigationStack {
      AboutRoostView(
        preferences: PreferencesModel(store: UXPreviewPreferences()),
        updates: AppUpdateModel(checker: UXPreviewUpdateChecker()))
    }
  }
#endif
