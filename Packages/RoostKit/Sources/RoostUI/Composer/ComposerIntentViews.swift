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

    private let columns = [GridItem(.adaptive(minimum: 104), spacing: 6)]

    var body: some View {
      NavigationStack {
        VStack(spacing: 0) {
          ScrollView {
            LazyVGrid(columns: columns, spacing: 6) {
              ForEach(model.items) { item in
                Button {
                  choose(item)
                } label: {
                  GiphyPreview(
                    url: item.thumbnailURL ?? item.previewURL, images: images,
                    environment: environment
                  )
                  .frame(width: 104, height: 104)
                  .clipShape(RoundedRectangle(cornerRadius: ReadingStyle.controlRadius))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.altText ?? String(localized: "GIF"))
                .accessibilityIdentifier("composer-gif-" + item.assetID)
              }
            }.padding(6)
            if model.loadingMore { InlineState(loading: Text("Loading…")) }
            if model.failed && !model.items.isEmpty {
              InlineState(
                failure: Text("GIFs could not be read."),
                retry: RetryAction { Task { await model.retry() } })
            }
            if model.canLoadMore && !model.failed {
              Button {
                Task { await model.loadMore() }
              } label: {
                Text("Load more").frame(minHeight: ReadingStyle.minimumTap)
              }
              .disabled(model.loadingMore)
              .accessibilityIdentifier("composer-gif-more")
            }
          }
        }
        .overlay {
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
      Group {
        if let image = presentation.image {
          Image(decorative: image.decoded.image, scale: 1)
            .resizable()
            .scaledToFill()
        } else {
          Rectangle().fill(.quaternary)
            .overlay {
              if presentation.phase == .failed {
                Image(systemName: "photo").foregroundStyle(.secondary)
              } else {
                ProgressView()
              }
            }
        }
      }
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
    @FocusState private var searchFocused: Bool

    var body: some View {
      NavigationStack {
        List {
          let tags = composer.tags(for: attachmentID)
          if !tags.isEmpty {
            Section("Tagged") {
              ForEach(tags) { tag in
                HStack {
                  Text(tag.name ?? tag.username)
                  Text("@\(tag.username)").foregroundStyle(.secondary)
                  Spacer()
                  Button("Remove", role: .destructive) {
                    composer.removeTag(tag.user, from: attachmentID)
                  }
                  .accessibilityIdentifier("composer-tag-remove-" + tag.user.userID)
                }
              }
            }
          }
          Section {
            CapsuleSearchField(
              Text("Search people"),
              text: Binding(get: { model.text }, set: { model.update($0) }),
              focus: $searchFocused, fieldIdentifier: "composer-tag-search",
              clearIdentifier: "composer-tag-search-clear", submit: { searchFocused = false })
            ForEach(model.people) { user in
              let eligible = user.mediaTagging == true
              let already = tags.contains { $0.user == user.id }
              Button {
                composer.addTag(user, to: attachmentID)
              } label: {
                HStack {
                  VStack(alignment: .leading) {
                    Text(user.name)
                    Text("@\(user.username)").font(.footnote).foregroundStyle(.secondary)
                  }
                  Spacer()
                  if already {
                    Image(systemName: "checkmark")
                  } else if !eligible {
                    Text(
                      user.mediaTagging == false
                        ? "Can't be tagged in media" : "Tagging not stated"
                    )
                    .font(.footnote).foregroundStyle(.secondary)
                  }
                }
              }
              .disabled(!eligible || already)
              .accessibilityIdentifier("composer-tag-person-" + user.id.userID)
            }
          } footer: {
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
