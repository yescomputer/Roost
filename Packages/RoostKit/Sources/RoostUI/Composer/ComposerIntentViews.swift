import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

#if canImport(UIKit)

  /// The composer's GIF picker: X's own categories and search, with the previews loaded from the
  /// GIPHY host X's response named. The system photo and file pickers stay available separately.
  struct ComposerGifPicker: View {
    @Environment(\.dismiss) private var dismiss
    let model: GifSearchModel
    let images: any ImageLoading
    let environment: MediaEnvironment
    let choose: (GifCandidate) -> Void

    /// Edge to edge, as a photo grid: square cells at least this wide, `inlineGap` apart.
    private let columns = [
      GridItem(.adaptive(minimum: 104), spacing: ReadingStyle.inlineGap)
    ]

    var body: some View {
      NavigationStack {
        VStack(spacing: 0) {
          ScrollView {
            LazyVGrid(columns: columns, spacing: ReadingStyle.inlineGap) {
              ForEach(model.items) { item in
                Button {
                  choose(item)
                } label: {
                  // Each cell fills its column as a square, so the grid has no uneven gaps.
                  Color.clear.aspectRatio(1, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .overlay {
                      GiphyPreview(
                        url: item.thumbnailURL ?? item.previewURL, images: images,
                        environment: environment)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius))
                    .hairline(cornerRadius: ReadingStyle.mediaRadius)
                    .contentShape(RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.altText ?? String(localized: "GIF"))
                .accessibilityIdentifier("composer-gif-" + item.assetID)
                // Reaching the end reads the next page, as the timelines do.
                .onAppear {
                  if item.id == model.items.last?.id, model.canLoadMore, !model.failed,
                    !model.loadingMore
                  {
                    Task { await model.loadMore() }
                  }
                }
              }
            }.padding(ReadingStyle.inlineGap)
            if model.loadingMore { InlineState(loading: Text("Loading…")) }
            if model.failed && !model.items.isEmpty {
              InlineState(
                failure: Text("GIFs could not be read."),
                retry: RetryAction { Task { await model.retry() } })
            }
          }
        }
        .overlay {
          ZStack {
            if model.items.isEmpty {
              if model.loading {
                PageState(loading: Text("Loading…")).accessibilityIdentifier("composer-gif-loading")
              } else if model.failed {
                PageState(
                  failure: Text("GIFs could not be read."),
                  retry: RetryAction { Task { await model.loadCategory() } }
                ).accessibilityIdentifier("composer-gif-failed")
              } else {
                PageState(empty: Text("No GIFs found"), systemImage: "magnifyingglass")
                  .accessibilityIdentifier("composer-gif-empty")
              }
            }
          }
          .pageStateFade([model.items.isEmpty, model.loading, model.failed])
        }
        .searchable(
          text: Binding(get: { model.query }, set: { model.search($0) }),
          placement: .navigationBarDrawer(displayMode: .always), prompt: Text("Search GIFs")
        )
        .autocorrectionDisabled().textInputAutocapitalization(.never)
        .navigationTitle("GIFs")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            ModalCloseButton { dismiss() }.accessibilityIdentifier("composer-gif-cancel")
          }
        }
        .task { await model.loadCategory() }
        .onDisappear { model.stop() }
      }
    }
  }

  /// One GIPHY thumbnail through the credential-free loader.
  struct GiphyPreview: View {
    let url: URL
    let images: any ImageLoading
    let environment: MediaEnvironment
    @State private var presentation = ImagePresentation()

    var body: some View {
      // As every remote picture: a quiet placeholder while it loads, no spinner per tile, and
      // a picture that came over the network fades in.
      ZStack {
        Rectangle().fill(ReadingStyle.placeholderFill)
          .overlay {
            if presentation.phase == .failed {
              Image(systemName: "photo").foregroundStyle(.secondary)
            }
          }
        if let image = presentation.image {
          Image(decorative: image.decoded.image, scale: 1)
            .resizable()
            .scaledToFill()
            .transition(.opacity)
        }
      }
      .animation(
        presentation.image?.source == .network ? ReadingStyle.fade : nil,
        value: presentation.image != nil
      )
      .clipped()
      .task(id: url) {
        guard let resource = try? ImageVariantResolver.resolve(url) else {
          presentation.cancel()
          return
        }
        let request = ImageRequest(
          resource: resource, access: .publicResource,
          environment: environment, maximumDimension: 256, priority: ImageRequest.normalPriority)
        presentation.start(request, using: images)
      }
      .onDisappear { presentation.cancel() }
    }
  }

  /// The photo tag picker. A person X marks as unable to be tagged is shown disabled and cannot
  /// be added, and the model refuses that person too.
  struct ComposerTagPicker: View {
    @Environment(\.dismiss) private var dismiss
    let composer: ComposerModel
    let attachmentID: UUID
    let model: PhotoTagModel
    var images: (any ImageLoading)? = nil
    var environment = MediaEnvironment(isExpensive: false, isConstrained: false, isLowPower: false)

    var body: some View {
      NavigationStack {
        ReadingList {
          let tags = composer.tags(for: attachmentID)
          if !tags.isEmpty {
            Section("Tagged") {
              ForEach(tags) { tag in
                UserRow(
                  name: tag.name ?? tag.username, username: tag.username, avatar: nil,
                  owner: composer.owner, images: images, environment: environment
                ) {
                  EmptyView()
                } trailing: {
                  Button {
                    composer.removeTag(tag.user, from: attachmentID)
                  } label: {
                    Label("Remove", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                      .symbolRenderingMode(.hierarchical).foregroundStyle(.secondary)
                      .minimumTapTarget()
                  }
                  .buttonStyle(.plain)
                  .accessibilityIdentifier("composer-tag-remove-" + tag.user.userID)
                }
              }
            }
          }
          Section {
            ForEach(model.people) { user in
              let eligible = user.mediaTagging == true
              let already = tags.contains { $0.user == user.id }
              Button {
                composer.addTag(user, to: attachmentID)
              } label: {
                UserRow(
                  name: user.name, username: user.username, avatar: user.avatarURL,
                  owner: composer.owner, images: images, environment: environment
                ) {
                  if !eligible {
                    Text(
                      user.mediaTagging == false
                        ? "Can't be tagged in media" : "Tagging not stated"
                    )
                    .foregroundStyle(.secondary)
                  }
                } trailing: {
                  if already {
                    Image(systemName: "checkmark").foregroundStyle(.tint)
                      .accessibilityLabel(Text("Tagged"))
                  }
                }
              }
              .buttonStyle(.plain)
              .disabled(!eligible || already)
              .accessibilityIdentifier("composer-tag-person-" + user.id.userID)
            }
            if model.loading {
              InlineState(loading: Text("Loading…"))
            } else if model.failed {
              InlineState(
                failure: Text("Couldn't search people."),
                retry: RetryAction(identifier: "composer-tag-retry") { model.update(model.text) }
              )
              .accessibilityElement(children: .contain)
              .accessibilityIdentifier("composer-tag-failed")
            }
          }
        }
        // The same search field as the GIF picker: the system's, always in view.
        .searchable(
          text: Binding(get: { model.text }, set: { model.update($0) }),
          placement: .navigationBarDrawer(displayMode: .always), prompt: Text("Search people")
        )
        .autocorrectionDisabled().textInputAutocapitalization(.never)
        .navigationTitle("Tag people")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .confirmationAction) {
            ModalDoneButton { dismiss() }.accessibilityIdentifier("composer-tag-done")
          }
        }
        .onDisappear { model.stop() }
      }
    }
  }

  /// The GIF description field: X always states one, so an empty field is prompted for rather
  /// than guessed.
  struct ComposerGifDescription: View {
    let model: ComposerModel
    var body: some View {
      VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
        ComposerFieldTitle(Text("Description (ALT)")).accessibilityHidden(true)
        TextField(
          "GIF description",
          text: Binding(
            get: { model.gifAltText ?? "" }, set: { model.setGifAltText($0) }),
          axis: .vertical
        )
        .lineLimit(1...4)
        .composerField()
        .accessibilityIdentifier("composer-gif-alt")
      }
    }
  }

  /// The read-only Post Video source: the other post's author and a way to remove it.
  struct ComposerVideoSourceRow: View {
    let model: ComposerModel
    let source: DraftVideoSource

    var body: some View {
      HStack(spacing: 10) {
        Image(systemName: "video.fill").foregroundStyle(.secondary)
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 2) {
            Text("Video from")
            Text("@" + source.username).foregroundStyle(.secondary)
          }
          Text("Removing it publishes an ordinary post.")
            .font(.caption).foregroundStyle(.secondary)
        }
        Spacer()
        Button(role: .destructive) {
          model.removeVideoSource()
        } label: {
          Label("Remove", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
            .minimumTapTarget()
        }
        .disabled(model.mediaIntentLocked || model.postState == .posting)
        .accessibilityIdentifier("composer-video-source-remove")
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("composer-video-source")
    }
  }
#endif
