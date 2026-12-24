import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

/// Release-safe, local display data. It has no image, card, media or translation resource.
nonisolated enum PostAppearancePreviewData {
  static let owner = AccountRef(id: AccountID(userID: "appearance-preview"), sessionGeneration: 1)
  static var post: PostRowModel {
    PostRowModel(
      id: PostIdentity(postID: "appearance-preview-post"), owner: owner, revision: 1,
      author: UserRowModel(
        id: UserIdentity(userID: "appearance-preview"), name: "Roost", username: "roost",
        avatar: nil, bio: nil, followers: nil, following: nil, verified: true, available: true),
      text: AttributedString(
        String(
          localized: "Appearance preview text",
          defaultValue: "A quiet afternoon with a good book.\n读几页书，享受一段安静的时间。")), createdAt: nil,
      counts: [
        .replies: 123, .reposts: 4567, .likes: 12345, .bookmarks: 890, .views: 1_234_567,
      ],
      media: [], quote: nil, repostedBy: nil, article: nil, available: true,
      translatable: true)
  }
}

/// Even a future accidental image reference cannot make this preview use a transport.
private actor AppearancePreviewImages: ImageLoading {
  func validateAccess(_ access: ImageAccess) throws { throw ImageLoadError.unavailable }
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) throws -> LoadedImage { throw ImageLoadError.unavailable }
}

struct PostAppearancePreview: View {
  let preferences: PreferencesModel
  private static let images = AppearancePreviewImages()
  var body: some View {
    TimelinePostView(
      post: PostAppearancePreviewData.post, images: Self.images,
      environment: MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false),
      previewOnly: true, openMedia: { _, _ in }
    )
    .transformEnvironment(\.readingServices) {
      $0.preferences = preferences
      $0.postTranslator = nil
    }
    .transformEnvironment(\.readingDisplay) {
      $0.lineHeight = preferences.lineHeight
      $0.mediaSize = preferences.mediaSize
      $0.density = preferences.readingDensity
    }
    .readingTypography(preferences.textSize)
    .padding(.top, ReadingLayout(preferences.readingDensity).rowTop)
    .padding(.bottom, ReadingLayout(preferences.readingDensity).rowBottom)
    .transformEnvironment(\.postActions) {
      $0.interactions = nil
      $0.compose = nil
      $0.pollVoting = nil
    }
    .environment(\.openRoute, nil)
    .accessibilityIdentifier("post-appearance-preview")
  }
}

/// A fixed reference while editing on roomy screens; the same preview scrolls at large sizes.
struct AppearanceSettingsForm<Content: View>: View {
  let preferences: PreferencesModel
  /// The sample post goes under the choices where the page is short.
  var previewLast = false
  @ViewBuilder let content: Content
  @Environment(\.dynamicTypeSize) private var typeSize
  var body: some View {
    GeometryReader { geometry in
      let pinned =
        geometry.size.height >= 650 && !typeSize.isAccessibilitySize
        && preferences.textSize == .standard
      ReadingForm {
        if !pinned, !previewLast { sample }
        content
        if !pinned, previewLast { sample }
      }
      .closeSections(previewLast)
      // The pinned preview is a bar the settings scroll under, in the column of the page's other
      // bars; a hard edge keeps their text from showing through the post.
      .pageStatusBars(edge: .top) {
        if pinned {
          PostAppearancePreview(preferences: preferences).readingColumn()
        }
      }
      .topBarScrollEdge(pinned)
    }
  }

  /// The post starts where the settings rows' text starts; its own row padding is the only
  /// space above and below it.
  private var sample: some View {
    Section("Preview") {
      PostAppearancePreview(preferences: preferences)
        .listRowInsets(
          EdgeInsets(
            top: 0, leading: ReadingStyle.pageInset, bottom: 0, trailing: ReadingStyle.pageInset)
        )
        .listRowBackground(Color.clear)
    }
  }
}

extension View {
  /// A short page keeps its groups close, so the first two clear the floating tab bar.
  @ViewBuilder fileprivate func closeSections(_ close: Bool) -> some View {
    #if os(iOS)
      listSectionSpacing(close ? .compact : .default)
    #else
      self
    #endif
  }
}
