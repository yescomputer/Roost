import Foundation
import RoostAppleBridges
import RoostApplication
import RoostDiagnostics
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPlatform
import SwiftUI

struct MediaGalleryView: View {
  let item: GalleryItem
  let images: any ImageLoading
  let environment: MediaEnvironment
  let bridge: GalleryPresentationBridge?
  let onDismiss: (@MainActor () -> Void)?
  @Environment(\.readingServices) private var readingServices
  @Environment(\.readingDisplay.imageQuality) private var imageQuality
  @Environment(\.timelineExposureEnabled) private var exposureEnabled
  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase
  #if DEBUG
    @Environment(\.readingDiagnostics.debugProbeSink) private var debugProbeSink

    private func attachGalleryObservation() {
      playback.debugProbeSink = debugProbeSink
    }

    private func recordDelayedGalleryState() async {
      guard debugProbeSink.gallery != nil else { return }
      do {
        try await Task.sleep(for: .seconds(1))
        playback.runtimeEvidence("gallery-after-one-second")
      } catch is CancellationError {
        return
      } catch {
        Diagnostics(category: .ui).record(
          .runtimeEvidenceFailed, cause: FailureCategory.classify(error))
      }
    }
  #else
    private func attachGalleryObservation() {}
    private func recordDelayedGalleryState() async {}
  #endif
  private var preferences: PreferencesModel? { readingServices.preferences }
  private var saver: MediaSaver? { readingServices.mediaSaver }
  private var operations: MediaOperations? { readingServices.mediaOperations }
  private var playbackPool: InlinePlaybackPool? { readingServices.inlinePlaybackPool }
  private var sensitiveSettings: SensitiveMediaSettingsModel? {
    readingServices.sensitiveMediaSettings
  }
  private var validator: MediaAccessValidator? { readingServices.mediaAccessValidator }
  @State private var surface = MediaSurfaceModel()
  @State private var playback: GalleryPlaybackModel
  @State private var batch: MediaSaveBatch?
  @State private var sharing = MediaShareModel()
  @State private var original = Set<MediaIdentity>()
  @State private var retry = UUID()
  @State private var showsResults = false
  /// The reader closed the save notice; the next save shows it again.
  @State private var saveNoticeDismissed = false
  @State private var fullscreen = false
  @State private var landscapeViewport = false
  @State private var showsVideoTools = false
  /// Photos only: a single tap hides the bars to look at the image alone.
  @State private var photoChromeHidden = false
  @State private var currentPhotoZoomed = false
  @State private var resetZoomToken = 0
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.dynamicTypeSize) private var dynamicType
  @State private var handledEnd: UUID?
  init(
    item: GalleryItem, images: any ImageLoading, environment: MediaEnvironment,
    playback: GalleryPlaybackModel = GalleryPlaybackModel(),
    bridge: GalleryPresentationBridge? = nil,
    onDismiss: (@MainActor () -> Void)? = nil
  ) {
    self.item = item
    self.images = images
    self.environment = environment
    self.playback = playback
    self.bridge = bridge
    self.onDismiss = onDismiss
  }
  private func requestDismiss() {
    if let onDismiss {
      onDismiss()
    } else {
      dismiss()
    }
  }
  private var owns: Bool {
    operations == nil || (operations?.owner == item.owner && operations?.isInvalidated != true)
  }
  /// The opening post's checked access shows the media at once; the validator's later answers
  /// replace it, and only a confirmed restriction or deletion takes it away.
  private var access: MediaAccess {
    let base = surface.access ?? item.viewingAccess
    return item.revealed ? base.revealedForViewing() : base
  }
  private var canView: Bool {
    owns && access.canView(item.media)
      && item.playbackContext?.accepts(item.owner) != false
  }
  private var canSave: Bool { canView && access.canRequestDownload(item.media) }
  private var playbackQuality: VideoQuality {
    item.playbackQuality(fallback: preferences?.videoQuality ?? .auto)
  }
  private var savedCount: Int { item.collection.filter { isSaved($0.id) }.count }
  private var isPhoto: Bool { item.media.kind == .image }
  private var videoImmersive: Bool {
    owns && item.media.kind == .video && !showsVideoTools && (fullscreen || landscapeViewport)
  }
  private var immersive: Bool {
    videoImmersive || (owns && isPhoto && photoChromeHidden)
  }
  var body: some View {
    return NavigationStack {
      ZStack {
        galleryContent
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(.black)
          // Photos always span the full canvas so toggling chrome never resizes the
          // `GeometryReader`, shifts zoom, or invalidates `RemoteImage`'s bucketed request size.
          .ignoresSafeArea(.container, edges: (isPhoto || immersive) ? .all : [])
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(.black)
      // One item needs no title over it; several show their position instead.
      .navigationTitle(item.collection.count == 1 ? Text(verbatim: "") : galleryTitle)
      #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(immersive ? .hidden : .visible, for: .navigationBar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
          if !isPhoto, !immersive {
            galleryBottomChrome
          }
        }
        .overlay(alignment: .bottom) {
          if isPhoto {
            galleryBottomChrome
            .opacity(immersive ? 0 : 1)
            .allowsHitTesting(!immersive)
            .accessibilityHidden(immersive)
          }
        }
      #else
        .overlay(alignment: .bottom) { galleryNotice }
      #endif
      .toolbar { controls }
      .overlay(alignment: .top) {
        if videoImmersive { videoOverlayControls }
      }
      // Inside the safe area, so a full-screen video never puts it behind the Dynamic Island.
      .overlay(alignment: .top) {
        ZStack {
          if canView, item.media.kind == .video, playback.isHoldingPlaybackRate {
            VideoHoldRateToast(rate: playback.activeHoldPlaybackRate)
              .padding(.top, ReadingStyle.columnSpacing)
              .transition(ReadingStyle.insertion(reduced: reduceMotion, anchor: .top))
          }
        }
        // The hold that shows the rate is what brings the toast in and takes it away.
        .animation(
          ReadingStyle.motion(reduced: reduceMotion), value: playback.isHoldingPlaybackRate)
      }
    }
    .onGeometryChange(for: Bool.self, of: { $0.size.width > $0.size.height }) { landscape in
      landscapeViewport = landscape
      showsVideoTools = false
    }
    #if os(iOS)
      .statusBarHidden(immersive)
      .persistentSystemOverlays(immersive ? .hidden : .automatic)
    #endif
    .preferredColorScheme(.dark)
    .onAppear {
      bridge?.playback = playback
    }
    .task(
      id: PlaybackInput(
        media: item.media, owner: item.owner, retry: retry,
        quality: playbackQuality, environment: environment, allowed: canView)
    ) {
      bridge?.playback = playback
      guard canView else {
        playback.stop()
        return
      }
      if batch == nil {
        batch =
          operations?.batch(
            owner: item.owner, post: item.post, media: item.collection, appearance: item.appearance)
          ?? MediaSaveBatch(
            owner: item.owner, media: item.collection, post: item.post, appearance: item.appearance)
      }
      playback.sceneChanged(scenePhase)
      attachGalleryObservation()
      if [.video, .animatedGIF].contains(item.media.kind) {
        await playback.start(
          media: item.media, owner: item.owner, images: images, pool: playbackPool,
          quality: playbackQuality, environment: environment, context: item.playbackContext)
        await recordDelayedGalleryState()
      } else {
        playback.leavePage()
      }
    }
    .onChange(of: owns) {
      if !owns {
        close()
        requestDismiss()
      }
    }
    .task(id: sensitiveSettings?.settings(for: item.owner)) {
      if let validator, let appearance = item.appearance {
        await surface.watch(appearance: appearance, owner: item.owner, validator: validator)
      }
    }
    .onChange(of: surface.access) {
      if !access.isAllowed {
        close()
        sharing.cancel()
        batch?.cancel()
      }
    }
    .onChange(of: canView) {
      if !canView {
        currentPhotoZoomed = false
        close()
        if item.playbackContext?.accepts(item.owner) == false { requestDismiss() }
      }
    }
    .onChange(of: scenePhase) { playback.sceneChanged(scenePhase) }
    .onChange(of: playback.endEvent) { closeAtEndIfAllowed() }
    .onChange(of: playback.displayIsLandscape) { openFullscreenIfAllowed() }
    .onChange(of: item.selectedID) {
      sharing.cancel()
      fullscreen = false
      showsVideoTools = false
      currentPhotoZoomed = false
      bridge?.notifySelectionChanged(item.selectedID)
    }
    .onChange(of: batch?.running) {
      if batch?.running == true { saveNoticeDismissed = false }
    }
    .onChange(of: showsResults) {
      bridge?.hasInternalOverlay = showsResults || sharing.file != nil
    }
    .onChange(of: sharing.file != nil) {
      bridge?.hasInternalOverlay = showsResults || sharing.file != nil
    }
    .sheet(isPresented: $showsResults) {
      if let batch, let saver {
        MediaSaveResultsView(
          presentation: MediaSavePresentation(
            owner: item.owner, media: item.collection, batch: batch),
          saver: saver, images: images, environment: environment, allowed: canView)
      }
    }
    .sheet(
      item: Binding(get: { sharing.file }, set: { if $0 == nil { sharing.finished() } }),
      onDismiss: { sharing.finished() }
    ) { file in
      MediaFileShareSheet(file: file) { sharing.finished() }
    }
    .onDisappear {
      // The system player's full screen only covers the gallery; leaving it here would
      // drop the player under it and show black.
      #if os(iOS)
        if playback.nativeFullScreen { return }
      #endif
      surface.stop()
      batch?.cancel()
      if let batch { operations?.releaseIfIdle(batch) }
      if sharing.file == nil { sharing.cancel() }
      #if os(iOS)
        if playback.player == nil { playback.stop() }
      #else
        playback.stop()
      #endif
    }
  }
  private var galleryContent: some View {
    VStack(spacing: 0) {
      if canView {
        #if os(iOS)
          if item.collection.count == 1 {
            page(item.media)
          } else {
            GalleryPagingView(
              collection: item.collection,
              selectedID: Binding(
                get: { item.selectedID }, set: { item.selectedID = $0 }
              ),
              isScrollEnabled: !playback.isHoldingPlaybackRate,
              reduceMotion: reduceMotion
            ) { media in
              page(media)
            }
          }
        #else
          page(item.media)
        #endif
      } else {
        PageState(failure: Text("Media unavailable"), systemImage: "photo")
      }
    }
  }
  /// Sharing tries again only after a check of the media's permission or visibility failed.
  private func shareRetry(after failure: MediaSaveFailure) -> FeedbackBanner.Action? {
    guard
      [.downloadPermissionReadFailed, .visibilityReadFailed, .visibilityUnknown].contains(failure),
      let saver, canSave
    else { return nil }
    return FeedbackBanner.Action(title: "Retry") {
      sharing.prepare(
        item.media, owner: item.owner, post: item.post, appearance: item.appearance,
        saver: saver,
        reportFailure: { owns && canView }
      ) { canSave }
    }
  }
  @ToolbarContentBuilder private var controls: some ToolbarContent {
    // Chrome over black media is white, as the bottom capsules are, not the accent.
    ToolbarItem(placement: .cancellationAction) {
      ModalCloseButton {
        closeForDismissal()
      }
      .tint(.white)
    }
    // Resetting a zoomed photo sits in the bar's other corner, on the same row and glass as
    // closing.
    if canView, isPhoto, currentPhotoZoomed, !immersive {
      ToolbarItem(placement: .primaryAction) {
        Button("Reset zoom", systemImage: "1.magnifyingglass") { resetZoomToken &+= 1 }
          .tint(.white)
          .accessibilityShowsLargeContentViewer()
          .accessibilityIdentifier("gallery-reset-zoom")
      }
    }
    if item.collection.count > 1 {
      ToolbarItem(placement: .principal) {
        Menu {
          Button("Previous media", systemImage: "chevron.left") { item.move(by: -1) }
            .disabled(item.index == 0).accessibilityIdentifier("gallery-previous")
          Button("Next media", systemImage: "chevron.right") { item.move(by: 1) }
            .disabled(item.index + 1 == item.collection.count)
            .accessibilityIdentifier("gallery-next")
        } label: {
          // "2 / 4" keeps the title short in every language; VoiceOver reads "2 of 4".
          // The position rolls to the next number as the pages do.
          Text(verbatim: "\(item.index + 1) / \(item.collection.count)")
            .font(.subheadline).monospacedDigit().foregroundStyle(.white).frame(
              minHeight: ReadingStyle.minimumTap
            )
            .contentTransition(.numericText(value: Double(item.index)))
            .animation(ReadingStyle.motion(reduced: reduceMotion), value: item.index)
            .accessibilityLabel(Text("\(item.index + 1) of \(item.collection.count)"))
        }
        .accessibilityShowsLargeContentViewer()
        .accessibilityIdentifier("gallery-position")
      }
    }
    // On iOS the actions sit in a safeAreaInset bottom bar rather than UIToolbar's .bottomBar:
    // on iOS 27 landscape UIToolbar mounts a full-screen overlay that breaks AX hit-testing for
    // trailing controls inside the paging TabView. macOS keeps them in the primary toolbar.
    #if !os(iOS)
      ToolbarItemGroup(placement: .primaryAction) {
        leadingBottomControls
        Spacer()
        if owns, let saver {
          trailingBottomControls(saver: saver)
        }
      }
    #endif
  }
  private var galleryTitle: Text { Text(item.media.kind == .animatedGIF ? "GIF" : "Media") }
  private var hasLeadingBottomControls: Bool {
    (owns && item.media.alt?.isEmpty == false)
      || (item.media.kind == .image && !original.contains(item.media.id)
        && imageQuality != .explicit(.original))
      || (owns && item.media.kind == .video)
  }
  #if os(iOS)
    /// The notices over the media sit right above the bar of controls, so they never cover it.
    private var galleryBottomChrome: some View {
      VStack(spacing: 0) {
        galleryNotice
        galleryBottomBar
      }
      .animation(ReadingStyle.motion(reduced: reduceMotion), value: noticeKind)
    }
    private var galleryBottomBar: some View {
      FloatingGlassGroup {
        HStack(spacing: ReadingStyle.cardInset) {
          if hasLeadingBottomControls {
            galleryCapsule { leadingBottomControls }
          }
          Spacer(minLength: ReadingStyle.columnSpacing)
          if owns, let saver {
            galleryCapsule { trailingBottomControls(saver: saver) }
          }
        }
        .padding(.horizontal, ReadingStyle.pageInset)
        .padding(.vertical, ReadingStyle.columnSpacing)
        // The bar is chrome over black: white controls, capped growth, and the large content
        // viewer on a long press instead.
        .foregroundStyle(.white).tint(.white)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
      }
      .transition(.opacity)
    }
    /// The gallery's two capsules of controls share one spacing and end padding, so they read as
    /// one family; their glass answers a press.
    private func galleryCapsule<Controls: View>(@ViewBuilder _ controls: () -> Controls)
      -> some View
    {
      HStack(spacing: ReadingStyle.inlineGap) { controls() }
        .padding(.horizontal, ReadingStyle.componentSpacing)
        .floatingGlass(in: Capsule(), style: .overMedia, interactive: true)
    }
  #endif
  private nonisolated enum NoticeKind: Equatable { case none, shareFailure, save, hidden }
  /// The one notice the gallery shows: a failed share, then the save, then why saving is off.
  private var noticeKind: NoticeKind {
    guard canView else { return .none }
    if sharing.failure != nil { return .shareFailure }
    if batch != nil, hasSaveResults, !saveNoticeDismissed { return .save }
    return canSave ? .none : .hidden
  }
  /// The app's bottom notices, on the glass for controls over media.
  @ViewBuilder private var galleryNotice: some View {
    switch noticeKind {
    case .none: EmptyView()
    case .shareFailure:
      if let failure = sharing.failure {
        FeedbackBanner(
          message: mediaSaveMessage(.failed(failure)), action: shareRetry(after: failure),
          dismiss: { sharing.clearFailure() }, glass: .overMedia
        )
        .accessibilityIdentifier("media-share-failure")
      }
    case .save:
      if let batch {
        MediaSaveBanner(
          presentation: MediaSavePresentation(
            owner: item.owner, media: item.collection, batch: batch),
          details: { showsResults = true }, dismiss: { saveNoticeDismissed = true },
          glass: .overMedia)
      }
    case .hidden:
      NoticeCardLayout(stacked: dynamicType.isAccessibilitySize, glass: .overMedia) {
        Label("This media is hidden or unavailable.", systemImage: "eye.slash")
          .font(.callout).foregroundStyle(Color.primary)
          .padding(.vertical, ReadingStyle.columnSpacing)
      } actions: {
        EmptyView()
      }
      .accessibilityIdentifier("media-download-not-allowed")
    }
  }
  @ViewBuilder private var leadingBottomControls: some View {
    if owns, item.media.alt?.isEmpty == false {
      MediaDescriptionButton(
        description: item.media.alt, isImage: item.media.kind == .image, placement: .center,
        inCapsule: true)
    }
    if item.media.kind == .image, !original.contains(item.media.id),
      imageQuality != .explicit(.original)
    {
      // A text title: the collapse arrows it had read as leaving full screen.
      Button {
        original.insert(item.media.id)
      } label: {
        // The short title where the bar is narrow or the text is large.
        ViewThatFits(in: .horizontal) {
          Text(dynamicType.isAccessibilitySize ? "Original" : "Original quality")
          Text("Original")
        }
        .font(.subheadline)
        .lineLimit(1)
        .padding(.horizontal, 6)
        .minimumTapTarget()
      }
      .accessibilityLabel(Text("Original quality"))
      .accessibilityShowsLargeContentViewer()
    }
    if owns, item.media.kind == .video {
      Menu {
        Picker(
          "Video playback quality",
          selection: Binding(
            get: { playbackQuality }, set: { item.selectQuality($0) })
        ) {
          ForEach(VideoQuality.allCases, id: \.self) { quality in
            Text(preferenceValue(.videoQuality, quality.rawValue)).tag(quality)
          }
        }
        Text("Applies to this video. Streaming may adjust quality to your connection.")
      } label: {
        Label("Video playback quality", systemImage: "slider.horizontal.3")
          .labelStyle(.iconOnly)
          .minimumTapTarget()
      }
      .disabled(!canView || playback.pipState != .idle)
      .accessibilityShowsLargeContentViewer()
      .accessibilityIdentifier("gallery-playback-quality")
      // No full-screen button of our own: AVKit's transport row already has one, and two
      // controls for one action sat a screen apart.
    }
  }
  @ViewBuilder private func trailingBottomControls(saver: MediaSaver) -> some View {
    if sharing.preparing {
      // Only the spinner, so the capsule keeps its width; VoiceOver still names the work.
      ProgressView().minimumTapTarget()
        .accessibilityLabel(Text("Preparing media…"))
    } else {
      Button {
        sharing.prepare(
          item.media, owner: item.owner, post: item.post, appearance: item.appearance,
          saver: saver,
          reportFailure: { owns && canView }
        ) { canSave }
      } label: {
        Label("Share…", systemImage: "square.and.arrow.up")
          .labelStyle(.iconOnly)
          .minimumTapTarget()
      }
      .accessibilityShowsLargeContentViewer()
      .accessibilityIdentifier("media-share")
      .disabled(batch?.running == true || showsResults || !canSave)
    }
    if batch?.running == true {
      Button {
        batch?.cancel()
      } label: {
        Text(stopTitle).font(.subheadline).padding(.horizontal, 8).minimumTapTarget()
      }
      .disabled(batch?.cancelling == true)
      .accessibilityIdentifier("media-save-stop")
    } else if item.collection.count == 1, item.media.kind == .image {
      Button {
        batch?.save([item.media.id], using: saver)
      } label: {
        Label("Save to Photos", systemImage: "square.and.arrow.down")
          .labelStyle(.iconOnly)
          .minimumTapTarget()
      }
      .disabled(sharing.preparing || savedCount == item.collection.count || !canSave)
      .accessibilityShowsLargeContentViewer()
      .accessibilityIdentifier("media-save")
    } else {
      Menu {
        Button("Save to Photos", systemImage: "square.and.arrow.down") {
          batch?.save([item.media.id], using: saver)
        }.disabled(isSaved(item.media.id) || !canSave)
          .accessibilityIdentifier("media-save-current")
        if [.video, .animatedGIF].contains(item.media.kind), let batch {
          Menu {
            VideoSaveOptions(media: item.media, access: access) { choice in
              batch.select(choice, for: item.media.id)
              batch.save([item.media.id], using: saver)
            }
          } label: {
            Text("Save current media at quality")
          }.accessibilityIdentifier("media-download-quality")
        }
        if item.collection.count > 1 {
          Divider()
          MediaSaveScopeActions(media: item.collection) { ids, selection in
            if let selection {
              for id in ids { batch?.select(selection, for: id) }
            }
            batch?.save(ids, using: saver)
            showsResults = true
          }
        }
        // Results stay in this menu, so a save does not add a button that moves the
        // others and hides the position.
        if hasSaveResults {
          Divider()
          Button("Save results", systemImage: "list.bullet") { showsResults = true }
            .disabled(sharing.preparing)
            .accessibilityIdentifier("media-save-results")
        }
      } label: {
        Label("Save to Photos", systemImage: "square.and.arrow.down")
          .labelStyle(.iconOnly)
          .minimumTapTarget()
      } primaryAction: {
        batch?.save([item.media.id], using: saver)
      }
      .disabled(sharing.preparing || savedCount == item.collection.count || !canSave)
      .accessibilityIdentifier("media-save")
    }
  }
  private var hasSaveResults: Bool {
    batch?.running == true || batch?.states.values.contains(where: { $0 != .pending }) == true
  }
  private var stopTitle: LocalizedStringKey {
    batch?.cancelling == true ? "Stopping…" : "Stop saving"
  }
  private struct PlaybackInput: Equatable {
    let media: Media
    let owner: AccountRef
    let retry: UUID
    let quality: VideoQuality
    let environment: MediaEnvironment
    let allowed: Bool
  }
  private func closeAtEndIfAllowed() {
    guard let token = playback.endEvent, token != handledEnd else { return }
    handledEnd = token
    // A blocked end is discarded: closing a later share/PiP never closes the gallery.
    guard preferences?.closeVideoAtEnd == true, owns, scenePhase == .active,
      item.collection.count == 1, item.media.kind == .video,
      playback.presents(item.media, owner: item.owner), playback.pipState == .idle,
      batch?.running != true, !showsResults, !sharing.preparing, sharing.file == nil,
      exposureEnabled
    else { return }
    fullscreen = false
    closeForDismissal()
  }
  private func openFullscreenIfAllowed() {
    guard preferences?.landscapeVideoFullscreen == true, owns, scenePhase == .active,
      item.media.kind == .video, playback.displayIsLandscape == true,
      playback.presents(item.media, owner: item.owner),
      !fullscreen, playback.pipState == .idle, batch?.running != true, exposureEnabled,
      !showsResults, sharing.file == nil, !sharing.preparing
    else { return }
    fullscreen = true
  }
  private var videoOverlayControls: some View {
    HStack {
      Button {
        closeForDismissal()
      } label: {
        Label("Close", systemImage: "xmark").labelStyle(.iconOnly)
          .minimumTapTarget().floatingGlass(in: Circle(), interactive: true)
      }
      .keyboardShortcut(.cancelAction)
      .buttonStyle(.plain)
      .accessibilityShowsLargeContentViewer()
      .accessibilityIdentifier("gallery-close-fullscreen")
      Spacer()
      Button {
        // The bars come back and the video makes room for them in one motion; D31 keeps them
        // beside the video rather than over it, so its size does change.
        withAnimation(ReadingStyle.motion(reduced: reduceMotion)) { showsVideoTools = true }
      } label: {
        Label("Show media controls", systemImage: "ellipsis").labelStyle(.iconOnly)
          .minimumTapTarget().floatingGlass(in: Circle(), interactive: true)
      }
      .buttonStyle(.plain)
      .accessibilityShowsLargeContentViewer()
      .accessibilityIdentifier("gallery-show-controls")
    }
    // The same system glass as the bar's close button in the ordinary mode, so switching modes
    // changes only where they sit. AVKit owns its top transport row; ours stay below it,
    // without changing the player's viewport or replacing its system controls.
    .foregroundStyle(.white)
    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    .padding(.horizontal, ReadingStyle.pageInset).padding(.top, Self.immersiveControlsTop)
  }
  /// How far below the top the immersive video's controls sit: under AVKit's transport row.
  private static let immersiveControlsTop: CGFloat = 52
  private func page(_ media: Media) -> some View {
    GalleryMediaPage(
      media: media, owner: item.owner, selection: item,
      images: images, environment: environment, playback: playback,
      originalQuality: Binding(
        get: { original.contains(media.id) },
        set: { if $0 { original.insert(media.id) } else { original.remove(media.id) } }),
      resetZoomToken: resetZoomToken,
      retry: { retry = UUID() },
      toggleChrome: { withAnimation(ReadingStyle.fade) { photoChromeHidden.toggle() } },
      onSelectedZoomedChange: { zoomed in
        if media.id == item.selectedID {
          // "Reset zoom" comes into the bar with the zoom, and leaves with it.
          withAnimation(ReadingStyle.motion(reduced: reduceMotion)) { currentPhotoZoomed = zoomed }
          bridge?.isCurrentPhotoZoomed = zoomed
        }
      })
  }
  private func isSaved(_ id: MediaIdentity) -> Bool {
    if case .saved = batch?.states[id] { true } else { false }
  }
  private func close() {
    batch?.cancel()
    sharing.cancel()
    playback.stop()
  }
  /// Closing by the reader's choice: the video pauses under its cover, which flies back to the
  /// post, and the gallery's own host ends playback once it has gone. Without that host the
  /// gallery ends playback at once.
  private func closeForDismissal() {
    if bridge != nil {
      batch?.cancel()
      sharing.cancel()
      playback.beginDismissal()
    } else {
      close()
    }
    requestDismiss()
  }
}
