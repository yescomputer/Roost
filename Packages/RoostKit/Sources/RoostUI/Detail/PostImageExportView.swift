#if canImport(UIKit)
  import RoostAppleBridges
  import RoostApplication
  import RoostMedia
  import RoostPlatform
  import RoostDomain
  import SwiftUI

  struct PostImageExportView: View {
    let snapshot: PostImageSnapshot
    let images: any ImageLoading
    let environment: MediaEnvironment
    let saver: MediaSaver
    @State private var model = PostImageExportModel()
    @State private var options = PostImageRenderOptions(
      style: .system, includesTranslation: true, showsQRCode: true)
    @Environment(\.readingServices.mediaAccessValidator) private var validator
    @Environment(\.readingServices.sensitiveMediaSettings) private var sensitiveSettings
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicType
    @Environment(\.locale) private var locale
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    #if DEBUG
      @Environment(\.readingDiagnostics.debugProbeSink) private var debugProbeSink

      private func attachExportObservation() {
        model.debugProbeSink = debugProbeSink
      }
    #else
      private func attachExportObservation() {}
    #endif

    var body: some View {
      NavigationStack {
        ScrollView {
          VStack(alignment: .leading, spacing: ReadingStyle.groupGap) {
            optionsBar
            if snapshot.hasVideoOrGIF {
              Text("Videos and GIFs appear as still images.")
                .font(.footnote).foregroundStyle(.secondary)
                .accessibilityIdentifier("post-image-static-preview-note")
            }
            if model.preparing {
              StatusRow(working: Text("Preparing sharing image…"))
                .accessibilityIdentifier("post-image-preparing")
            }
            if let artifact = model.artifact {
              VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
                // The poster's own edge, so a white poster on a light sheet still has one.
                Image(artifact.image, scale: 1, label: Text("Post sharing image preview"))
                  .resizable().scaledToFit()
                  .clipShape(RoundedRectangle(cornerRadius: ReadingStyle.cardRadius))
                  .hairline(cornerRadius: ReadingStyle.cardRadius)
                  .accessibilityIdentifier("post-image-preview")
                Text("Image: \(artifact.width) × \(artifact.height) pixels")
                  .font(.footnote).monospacedDigit().foregroundStyle(.secondary)
                  .accessibilityIdentifier("post-image-dimensions")
              }
            }
            if let failure = model.failure {
              StatusRow(
                tone: .failure, Text(failureMessage(failure)),
                retry: model.canRegenerate
                  ? RetryAction(
                    title: "Generate again", identifier: "post-image-regenerate", perform: generate)
                  : nil)
            } else if model.canRegenerate {
              Button("Generate again", systemImage: "arrow.clockwise") { generate() }
                .buttonStyle(.bordered).controlSize(.large)
                .accessibilityIdentifier("post-image-regenerate")
            }
            if let failure = model.saveFailure {
              // Declined access is changed in Settings, as for saving from the gallery.
              StatusRow(
                tone: .failure, Text(saveFailureMessage(failure)),
                retry: failure == .notAllowed
                  ? RetryAction(title: "Open settings", identifier: "post-image-open-settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                  } : nil
              )
              .accessibilityIdentifier("post-image-save-failed")
            }
          }.padding(ReadingStyle.pageInset).frame(maxWidth: ReadingStyle.readingWidth)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Share as image").navigationBarTitleDisplayMode(.inline)
        .modifier(ReadingPageBackground())
        .pageStatusBars(edge: .bottom) {
          if model.artifact != nil { actions.pageStatusBarLayout() }
        }
        .toolbar {
          // Sharing the file is a page action in the bar; saving is the bottom's one button.
          if model.artifact != nil {
            ToolbarItem(placement: .primaryAction) {
              Button("Share…", systemImage: "square.and.arrow.up") {
                model.share(snapshot, saver: saver, validateSources: sourceValidation)
              }
              .disabled(model.saving || model.sharing || scenePhase != .active)
              .secondaryToolbarTool()
              .accessibilityIdentifier("post-image-share")
            }
          }
          ToolbarItem(placement: .cancellationAction) {
            ModalCloseButton {
              model.cancel()
              dismiss()
            }
            .disabled(model.saving).accessibilityIdentifier("post-image-close")
          }
        }
      }
      .interactiveDismissDisabled(model.saving)
      .task {
        attachExportObservation()
        generate()
      }
      .onDisappear { model.cancel() }
      .onChange(of: sensitiveSettings?.settings(for: snapshot.owner)) {
        model.cancel()
        generate()
      }
      .onChange(of: options) {
        guard !model.saving, !model.sharing, model.file == nil else { return }
        generate()
      }
      .sheet(
        item: Binding(
          get: { model.file },
          set: { value in if value == nil, let id = model.file?.id { model.shareFinished(id) } })
      ) { file in
        MediaFileShareSheet(file: file) { model.shareFinished(file.id) }
      }
      .onChange(of: scenePhase) {
        if scenePhase == .background, model.file == nil, !model.saving {
          model.suspendPreparation()
        } else if scenePhase == .active, model.artifact == nil, !model.preparing,
          model.failure == nil, !model.saving
        {
          generate()
        }
      }
    }
    private var actions: some View {
      VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
        if model.saving { StatusRow(working: Text("Saving…")) }
        if model.sharing { StatusRow(working: Text("Preparing media file…")) }
        if model.saved {
          StatusRow(tone: .success, Text("Saved to Photos"))
            .accessibilityIdentifier("post-image-saved")
        }
        Button {
          model.save(snapshot, saver: saver, validateSources: sourceValidation)
        } label: {
          Label("Save to Photos", systemImage: "square.and.arrow.down")
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent).controlSize(.large)
        .disabled(model.saving || model.sharing || model.saved || scenePhase != .active)
        .accessibilityIdentifier("post-image-save")
      }
    }
    private var sourceValidation: (@Sendable () async throws -> Void)? {
      guard let validator else { return nil }
      let sources = snapshot.sources
      let owner = snapshot.owner
      return {
        for source in sources {
          try await validator.imageSource(
            source.post, owner: owner, includesMedia: source.includesMedia)
        }
      }
    }
    /// The theme as segments (a menu when they do not fit), then the switches grouped in a card
    /// at the system's row size, as on a settings page.
    @ViewBuilder private var optionsBar: some View {
      let disabled = model.saving || model.sharing || model.file != nil
      VStack(alignment: .leading, spacing: ReadingStyle.cardInset) {
        Picker("Poster theme", selection: $options.style) {
          ForEach(PostImageStyle.allCases, id: \.self) { style in
            Text(styleTitle(style)).tag(style)
          }
        }
        .categoryPickerStyle()
        .disabled(disabled)
        .accessibilityIdentifier("post-image-style")
        if snapshot.canonicalURL != nil || snapshot.hasTranslation {
          VStack(spacing: 0) {
            if snapshot.canonicalURL != nil {
              Toggle("Include QR code", isOn: $options.showsQRCode)
                .frame(minHeight: ReadingStyle.minimumTap)
                .accessibilityIdentifier("post-image-qr-toggle")
            }
            if snapshot.canonicalURL != nil, snapshot.hasTranslation { Divider() }
            if snapshot.hasTranslation {
              Toggle("Include translation", isOn: $options.includesTranslation)
                .frame(minHeight: ReadingStyle.minimumTap)
                .accessibilityIdentifier("post-image-translation-toggle")
            }
          }
          .disabled(disabled)
          .padding(.horizontal, ReadingStyle.cardInset)
          .padding(.vertical, ReadingStyle.inlineGap)
          .readingCardSurface()
        }
      }
    }
    private func styleTitle(_ style: PostImageStyle) -> LocalizedStringKey {
      switch style {
      case .system: "System"
      case .light: "Light"
      case .dark: "Dark"
      case .paper: "Paper"
      }
    }
    private func generate() {
      model.generate(
        snapshot, images: images, environment: environment, colorScheme: colorScheme,
        dynamicType: dynamicType, locale: locale, layoutDirection: layoutDirection,
        options: options, validateSources: sourceValidation)
    }
    private func failureMessage(_ failure: PostImageExportFailure) -> String {
      switch failure {
      case .tooMuchContent:
        String(
          localized:
            "This post is too large for one complete sharing image. Share its link instead.")
      case .assetBudgetExceeded:
        String(
          localized: "The images exceed the local memory budget. No sharing image was generated.")
      case .renderingFailed, .encodingFailed:
        String(localized: "The sharing image could not be generated. Please try again.")
      case .visibilityRestricted:
        String(localized: "X restricted this post. A sharing image cannot be generated.")
      case .visibilityUnknown:
        String(localized: "X did not confirm this post is visible. Try again.")
      case .visibilityReadFailed:
        String(localized: "Could not check this post's visibility. Try again.")
      }
    }
    private func saveFailureMessage(_ failure: MediaSaveFailure) -> String {
      switch failure {
      // The same words as saving media for these, which say nothing about images.
      case .notAllowed, .restricted, .visibilityReadFailed, .visibilityUnknown:
        mediaSaveMessage(.failed(failure))
      default: String(localized: "The image file could not be saved or prepared. Please try again.")
      }
    }
  }
#endif
