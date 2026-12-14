import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostProtocol
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

private actor PostPreviewImages: ImageLoading {
  func validateAccess(_ access: ImageAccess) {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) throws -> LoadedImage { throw ImageLoadError.unavailable }
}

@MainActor @Suite(.serialized) struct PostActionHitRegionTests {
  private struct NoPreviewWrites: PostMutationPerforming {
    func perform(_ action: PostAction, desired: Bool, post: PostIdentity, owner: AccountRef)
      async throws -> MutationOutcome
    {
      throw URLError(.unsupportedURL)
    }
  }
  @Test func previewAndInteractiveRowsUseTheSameNativeActionsAndGeometry() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let preferences = PreferencesModel(store: PreferenceStore(persistence: database))
    await preferences.loadDevice()
    preferences.set(.showShare, value: "on")
    preferences.set(.showViews, value: "on")
    await preferences.flush()
    let interactions = PostInteractionsModel(
      coordinator: PostInteractionCoordinator(
        store: TimelineStore(), performer: NoPreviewWrites()))
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    defer {
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }
    func controls(_ view: UIView) -> [BoundedPostControl] {
      if let control = view as? BoundedPostControl { return [control] }
      return view.subviews.flatMap(controls)
    }
    for style in [CountDisplay.compact, .full] {
      preferences.set(.countDisplay, value: style.rawValue)
      await preferences.flush()
      var actual: [String: CGRect] = [:]
      for mode in [PostActionBar.Mode.interactive, .preview] {
        let host = UIHostingController(
          rootView:
            PostActionBar(post: PostAppearancePreviewData.post, mode: mode)
            .transformEnvironment(\.postActions) {
              $0.interactions = mode == .preview ? nil : interactions
            }
            .transformEnvironment(\.readingServices) { $0.preferences = preferences }
            .environment(\.locale, Locale(identifier: "en_US"))
            .frame(width: 350).fixedSize(horizontal: false, vertical: true))
        window.rootViewController = host
        window.makeKeyAndVisible()
        try await waitForNativeFrame { controls(host.view).count == 3 }
        let buttons = controls(host.view)
        #expect(
          Set(buttons.compactMap(\.accessibilityIdentifier)) == [
            "post-repost", "post-like", "post-bookmark",
          ])
        for button in buttons {
          let id = try #require(button.accessibilityIdentifier)
          let frame = button.convert(button.bounds, to: host.view)
          #expect(frame.width >= 44 && frame.height >= 44)
          if mode == .interactive {
            actual[id] = frame
          } else {
            let original = try #require(actual[id])
            #expect(abs(frame.width - original.width) < 1 && abs(frame.minY - original.minY) < 1)
          }
          if id == "post-like", style == .full { #expect(button.currentTitle == "12,345") }
        }
      }
    }
  }

  @Test func detailCountsHonorTheSameNumberPreferenceAsTheTimeline() async throws {
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    let interactions = PostInteractionsModel(
      coordinator: PostInteractionCoordinator(store: TimelineStore(), performer: NoPreviewWrites()))
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    defer {
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }
    func like(_ view: UIView) -> BoundedPostControl? {
      if let button = view as? BoundedPostControl, button.accessibilityIdentifier == "post-like" {
        return button
      }
      return view.subviews.lazy.compactMap(like).first
    }
    for style in [CountDisplay.compact, .full] {
      preferences.set(.countDisplay, value: style.rawValue)
      await preferences.flush()
      let host = UIHostingController(
        rootView: TimelinePostView(
          post: PostAppearancePreviewData.post,
          images: PostPreviewImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          expanded: true, openMedia: { _, _ in }
        )
        .transformEnvironment(\.postActions) { $0.interactions = interactions }
        .transformEnvironment(\.readingServices) { $0.preferences = preferences }
        .environment(\.locale, Locale(identifier: "en_US")).frame(width: 350))
      window.rootViewController = host
      window.makeKeyAndVisible()
      try await waitForNativeFrame { like(host.view)?.currentTitle != nil }
      let shown = try #require(like(host.view)?.currentTitle)
      if style == .full {
        #expect(shown == "12,345")
      } else {
        #expect(shown != "12,345" && shown.contains("12"))
      }
    }
  }

  /// The focused post's bar has a timeline row's actions in the same order, ending on the
  /// bookmark at the bar's trailing edge; its more menu sits in the header, above the bar.
  @Test func detailActionBarMatchesTheTimelineAndKeepsTheMenuInTheHeader() async throws {
    let preferences = PreferencesModel(
      store: PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true)))
    await preferences.loadDevice()
    let interactions = PostInteractionsModel(
      coordinator: PostInteractionCoordinator(store: TimelineStore(), performer: NoPreviewWrites()))
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    defer {
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }
    let actionIDs: Set = ["post-repost", "post-like", "post-bookmark"]
    func actions(_ view: UIView) -> [BoundedPostControl] {
      if let control = view as? BoundedPostControl {
        return actionIDs.contains(control.accessibilityIdentifier ?? "") ? [control] : []
      }
      return view.subviews.flatMap(actions)
    }
    // SwiftUI hosts the post's more menu in a button that opens its menu on a tap; the action
    // bar's own controls are excluded.
    func menus(_ view: UIView) -> [UIButton] {
      if view is BoundedPostControl { return [] }
      let own = (view as? UIButton).map { $0.showsMenuAsPrimaryAction ? [$0] : [] } ?? []
      return own + view.subviews.flatMap(menus)
    }
    let width: CGFloat = 350
    for expanded in [false, true] {
      let host = UIHostingController(
        rootView: TimelinePostView(
          post: PostAppearancePreviewData.post,
          images: PostPreviewImages(),
          environment: MediaEnvironment(
            isExpensive: false, isConstrained: false, isLowPower: false),
          expanded: expanded, openMedia: { _, _ in }
        )
        .transformEnvironment(\.postActions) { $0.interactions = interactions }
        .transformEnvironment(\.readingServices) { $0.preferences = preferences }
        .environment(\.locale, Locale(identifier: "en_US")).frame(width: width))
      window.rootViewController = host
      window.makeKeyAndVisible()
      try await waitForNativeFrame {
        host.view.layoutIfNeeded()
        return actions(host.view).count == 3 && !menus(host.view).isEmpty
      }
      let frames = actions(host.view).map {
        ($0.accessibilityIdentifier ?? "", $0.convert($0.bounds, to: host.view))
      }.sorted { $0.1.minX < $1.1.minX }
      #expect(frames.map(\.0) == ["post-repost", "post-like", "post-bookmark"])
      let bookmark = try #require(frames.last?.1)
      // The post is centred in the host at its fixed width.
      let trailing = host.view.bounds.midX + width / 2
      #expect(abs(bookmark.maxX - trailing) < 1, "bookmark \(bookmark) ends at \(trailing)")
      let found = menus(host.view)
      #expect(found.count == 1, "one more menu, expanded: \(expanded)")
      let menu = try #require(found.first).convert(found[0].bounds, to: host.view)
      #expect(menu.maxY <= bookmark.minY, "menu \(menu) sits above the bar \(bookmark)")
      #expect(abs(menu.maxX - trailing) < 1 && menu.width >= 44 && menu.height >= 44)
    }
  }

  @Test func readingActionsKeepTheir44PointBoundsBelowEveryVisibleBodyLine() async throws {
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    defer {
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }
    func controls(in view: UIView) -> [BoundedPostControl] {
      if let control = view as? BoundedPostControl { return [control] }
      return view.subviews.flatMap { controls(in: $0) }
    }
    for (density, gap) in [(ReadingDensity.compact, 4.0), (.comfortable, 6.0), (.spacious, 10.0)] {
      for expanded in [false, true] {
        var bodyFrame = CGRect.zero
        let host = UIHostingController(
          rootView: VStack(alignment: .leading, spacing: ReadingLayout(density).componentSpacing) {
            Text("First visible line\nLast visible line")
              .font(expanded ? .title3 : .body)
              .frame(maxWidth: .infinity, alignment: .leading)
              .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { bodyFrame = $0 }
            HStack(spacing: 12) {
              ReadingActionButton(title: "Show translation", identifier: "translation") {}
              ReadingActionButton(
                title: "Edit history", image: "clock.arrow.circlepath", identifier: "history"
              ) {}
            }
          }.frame(width: 340).fixedSize(horizontal: false, vertical: true).onTapGesture {})
        window.rootViewController = host
        window.makeKeyAndVisible()
        try await waitForNativeFrame {
          host.view.layoutIfNeeded()
          return bodyFrame.height > 0 && controls(in: host.view).count == 2
        }
        let buttons = controls(in: host.view)
        let frames = buttons.map { $0.convert($0.bounds, to: window) }
        print(
          "Reading action geometry: \(density), expanded=\(expanded), body=\(bodyFrame), controls=\(frames)"
        )
        for (button, frame) in zip(buttons, frames) {
          #expect(button.bounds.width >= 44)
          #expect(button.bounds.height >= 44, "Native bounds: \(button.bounds)")
          #expect(frame.width >= 44 && frame.height >= 44)
          #expect(button.contentHorizontalAlignment == .leading)
          #expect(button.titleColor(for: .normal) == button.tintColor)
          let leading: UIView = try #require(
            button.currentImage == nil ? button.titleLabel : button.imageView)
          #expect(abs(leading.frame.minX) < 0.000_001)
          if button.accessibilityIdentifier == "translation" {
            #expect(abs(leading.convert(leading.bounds, to: window).minX - bodyFrame.minX) < 0.01)
          }
          #expect(
            abs(frame.height - button.bounds.height) < 0.000_001,
            "Screen frame: \(frame); native bounds: \(button.bounds)")
          #expect(abs(frame.minY - bodyFrame.maxY - gap) < 1)
          for distance in [1.0, 9, 13, 24] {
            let point = CGPoint(x: frame.midX, y: frame.minY - distance)
            #expect(window.hitTest(point, with: nil) !== button)
          }
          for y in [bodyFrame.minY + 2, bodyFrame.maxY - 2] {
            #expect(window.hitTest(CGPoint(x: frame.midX, y: y), with: nil) !== button)
          }
          for y in [frame.minY + 2, frame.maxY - 2] {
            #expect(window.hitTest(CGPoint(x: frame.midX, y: y), with: nil) === button)
          }
        }
        #expect(!frames[0].intersects(frames[1]))
      }
    }
  }

  @Test func readingButtonsUseOneTintWithoutChangingActionBarCountColors() {
    let action = BoundedPostControl(frame: .zero)
    BoundedPostButton(
      count: "12", image: "heart.fill", tint: .pink, pending: false, selected: true,
      identifier: "like", action: {}
    ).update(action, isEnabled: true)
    #expect(action.tintColor == UIColor(Color.pink))
    #expect(action.titleColor(for: .normal) == UIColor.label.withAlphaComponent(0.7))
    let reading = BoundedPostControl(frame: .zero)
    BoundedPostButton(
      count: "Edit history", image: "clock.arrow.circlepath", tint: .blue, pending: false,
      selected: false, identifier: "history", contentStyle: .reading, action: {}
    ).update(reading, isEnabled: true)
    #expect(reading.tintColor == UIColor(Color.blue))
    #expect(reading.titleColor(for: .normal) == reading.tintColor)
    #expect(action.titleColor(for: .normal) == UIColor.label.withAlphaComponent(0.7))
  }

  @Test func repeatedRowUpdatesDoNotResetContentsOrInvalidateSize() {
    let control = PostControlUpdateSpy(frame: CGRect(x: 0, y: 0, width: 160, height: 44))
    var presses = 0
    var button = BoundedPostButton(
      count: "12", image: "heart", tint: .pink, pending: false, selected: false,
      identifier: "like", name: "Like", action: { presses += 1 })
    button.update(control, isEnabled: true)
    control.layoutIfNeeded()
    control.resetCounts()
    button = BoundedPostButton(
      count: "12", image: "heart", tint: .pink, pending: false, selected: false,
      identifier: "like", name: "Like", action: { presses += 10 })
    for _ in 0..<10 { button.update(control, isEnabled: true) }
    #expect(control.imageUpdates == 0)
    #expect(control.titleUpdates == 0)
    #expect(control.sizeInvalidations == 0)
    #expect(control.titleLabel?.adjustsFontForContentSizeCategory == true)
    #expect(
      control.preferredSymbolConfigurationForImage(in: .normal)
        == UIImage.SymbolConfiguration(textStyle: .body))
    control.sendActions(for: .touchUpInside)
    #expect(presses == 10)
  }

  /// The control keeps its measured size between requests, and a larger text size still
  /// widens it: the count font follows the reader's text size.
  @Test func measuredSizeIsReusedUntilTheTextSizeChanges() {
    let control = PostControlUpdateSpy(frame: CGRect(x: 0, y: 0, width: 160, height: 44))
    BoundedPostButton(
      count: "12,345", image: "heart", tint: .secondary, pending: false, selected: false,
      identifier: "like", name: "Like", action: {}
    ).update(control, isEnabled: true)
    let regular = control.intrinsicContentSize
    control.resetCounts()
    #expect(control.intrinsicContentSize == regular)
    #expect(control.sizeInvalidations == 0)
    control.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
    control.updateTraitsIfNeeded()
    #expect(control.sizeInvalidations > 0)
    #expect(control.intrinsicContentSize.width > regular.width)
  }

  @Test func changedContentsStillResizeAndUpdateSelectionAndPendingState() async throws {
    let control = PostControlUpdateSpy(frame: .zero)
    BoundedPostButton(
      count: "12", image: "heart", tint: .secondary, pending: false, selected: false,
      identifier: "like", name: "Like", action: {}
    ).update(control, isEnabled: true)
    let originalWidth = control.intrinsicContentSize.width
    control.resetCounts()
    BoundedPostButton(
      count: "12,345,678", image: "heart.fill", tint: .pink, pending: true, selected: true,
      identifier: "like", name: "Unlike", action: {}
    ).update(control, isEnabled: true)
    #expect(control.imageUpdates == 1)
    #expect(control.titleUpdates == 1)
    #expect(control.intrinsicContentSize.width > originalWidth)
    #expect(control.isSelected)
    #expect(!control.isEnabled)
    // A quick answer never shows a waiting state; a slow one dims the control.
    #expect(abs(control.alpha - 1) < 0.000_001)
    try await Task.sleep(for: BoundedPostControl.pendingDelay + .milliseconds(200))
    #expect(abs(control.alpha - 0.6) < 0.000_001)
    #expect(control.accessibilityLabel == "Unlike")
    #expect(control.accessibilityValue == "12,345,678")
    control.resetCounts()
    BoundedPostButton(
      count: "12,345,679", image: "heart.fill", tint: .pink, pending: true, selected: true,
      identifier: "like", name: "Unlike", action: {}
    ).update(control, isEnabled: true)
    #expect(control.imageUpdates == 0)
    #expect(control.titleUpdates == 1)
    #expect(control.sizeInvalidations == 1)
    control.resetCounts()
    BoundedPostButton(
      count: "12,345,679", image: "heart", tint: .pink, pending: true, selected: true,
      identifier: "like", name: "Unlike", action: {}
    ).update(control, isEnabled: true)
    #expect(control.imageUpdates == 1)
    #expect(control.titleUpdates == 0)
    #expect(control.sizeInvalidations == 1)
    BoundedPostButton(
      count: nil, image: "bookmark", tint: .blue, pending: false, selected: false,
      identifier: "bookmark", name: "Bookmark", action: {}
    ).update(control, isEnabled: false)
    #expect(control.currentTitle == nil)
    #expect(control.accessibilityValue == nil)
    #expect(!control.isSelected)
    #expect(abs(control.alpha - 1) < 0.000_001)
    // A known zero is not drawn but is still spoken.
    BoundedPostButton(
      count: nil, image: "heart", tint: .secondary, pending: false, selected: false,
      identifier: "like", name: "Like", spokenCount: "0", action: {}
    ).update(control, isEnabled: false)
    #expect(control.currentTitle == nil)
    #expect(control.accessibilityValue == "0")
    #expect(!control.isEnabled)
    #expect(abs(control.alpha - 1) < 0.000_001)
    #expect(control.intrinsicContentSize.width >= 44)
    #expect(control.intrinsicContentSize.height >= 44)
  }

  @Test func onlyChangedPaddingExplicitlyInvalidatesSize() {
    let control = PostControlUpdateSpy(frame: .zero)
    var button = BoundedPostButton(
      count: "GIF", image: "play.fill", tint: .primary, pending: false, selected: false,
      identifier: "play", horizontalPadding: 8, action: {})
    button.update(control, isEnabled: true)
    let paddedWidth = control.intrinsicContentSize.width
    control.resetCounts()
    button.update(control, isEnabled: true)
    #expect(control.sizeInvalidations == 0)
    button.horizontalPadding = 16
    button.update(control, isEnabled: true)
    #expect(control.sizeInvalidations == 1)
    #expect(control.intrinsicContentSize.width == paddedWidth + 16)
    control.resetCounts()
    button.update(control, isEnabled: true)
    #expect(control.sizeInvalidations == 0)
  }

  @Test func nativeActionNameCountAndPendingStateUpdateWithoutExpandingHitBounds() async throws {
    let host = UIHostingController(rootView: AnyView(EmptyView()))
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }
    func find(_ view: UIView) -> BoundedPostControl? {
      if let control = view as? BoundedPostControl { return control }
      return view.subviews.lazy.compactMap(find).first
    }
    for (name, count, selected, pending) in [
      ("Like", Optional("12"), false, false),
      ("Unlike", Optional("13"), true, false),
      ("Unlike", Optional("13"), true, true),
      ("Like", nil, false, false),
    ] {
      host.rootView = AnyView(
        BoundedPostButton(
          count: count, image: selected ? "heart.fill" : "heart", tint: .pink,
          pending: pending, selected: selected, identifier: "named-like", name: name, action: {}
        ).fixedSize())
      try await waitForNativeFrame {
        host.view.layoutIfNeeded()
        guard let control = find(host.view) else { return false }
        return control.accessibilityLabel == name && control.accessibilityValue == count
          && control.isSelected == selected && control.isEnabled == !pending
      }
      let control = try #require(find(host.view))
      #expect(control.bounds.width >= 44)
      #expect(control.bounds.height >= 44)
      #expect(!control.point(inside: CGPoint(x: -1, y: 22), with: nil))
    }
  }
  @Test func hostedTextControlUsesNativeBoundsForItsWhole44PointRegion() async throws {
    let host = UIHostingController(
      rootView: VStack(alignment: .leading, spacing: 8) {
        BoundedPostButton(
          count: "Report on X", image: "flag", tint: .secondary, pending: false,
          selected: false, identifier: "hosted-report", action: {}
        ).fixedSize().frame(minHeight: 44)
        BoundedPostButton(
          count: "Manage reply", image: "bubble.left", tint: .secondary, pending: false,
          selected: true, identifier: "hosted-management", action: {}
        ).fixedSize().frame(minHeight: 44)
      }.onTapGesture {})
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }
    for _ in 0..<10 {
      await Task.yield()
      host.view.layoutIfNeeded()
    }
    func find(_ view: UIView) -> [BoundedPostControl] {
      if let control = view as? BoundedPostControl { return [control] }
      return view.subviews.flatMap(find)
    }
    let controls = find(host.view)
    #expect(controls.count == 2)
    #expect(controls.map(\.isSelected) == [false, true])
    #expect(controls.map(\.currentTitle) == ["Report on X", "Manage reply"])
    for control in controls {
      #expect(control.bounds.height >= 44)
      for y in [2.0, Double(control.bounds.height - 2)] {
        let local = CGPoint(x: control.bounds.midX, y: y)
        let point = control.convert(local, to: host.view)
        #expect(control.point(inside: local, with: nil))
        #expect(host.view.hitTest(point, with: nil) === control)
      }
    }
  }

  @Test func playbackCapsuleIncludesTitleAndPaddingWithinItsNativeHitRegion() async throws {
    var toggles = 0
    let host = UIHostingController(
      rootView: BoundedPostButton(
        count: "GIF", image: "play.fill", tint: .primary, pending: false, selected: false,
        identifier: "inline-media-play", name: "Play media", horizontalPadding: 8
      ) { toggles += 1 }.fixedSize().background(.regularMaterial, in: Capsule()))
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }
    func find(_ view: UIView) -> BoundedPostControl? {
      if let control = view as? BoundedPostControl { return control }
      return view.subviews.lazy.compactMap(find).first
    }
    try await waitForNativeFrame {
      host.view.layoutIfNeeded()
      return find(host.view).map { $0.bounds.width > 44 } == true
    }
    let control = try #require(find(host.view))
    #expect(control.bounds.height >= 44)
    // Both capsule ends, the label area, and the upper/lower center reach the same button.
    for local in [
      CGPoint(x: 2, y: control.bounds.midY),
      CGPoint(x: control.bounds.maxX - 2, y: control.bounds.midY),
      CGPoint(x: control.bounds.midX, y: 2),
      CGPoint(x: control.bounds.midX, y: control.bounds.maxY - 2),
    ] {
      #expect(host.view.hitTest(control.convert(local, to: host.view), with: nil) === control)
      control.sendActions(for: .touchUpInside)
    }
    #expect(toggles == 4)
    for x in [-1.0, control.bounds.maxX + 1] {
      #expect(
        host.view.hitTest(control.convert(CGPoint(x: x, y: 22), to: host.view), with: nil)
          !== control)
    }
  }

  @Test func writeControlRejectsNearbyReadingTapsAndAcceptsItsOwn44PointRegion() {
    let host = UIView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
    let control = BoundedPostControl(frame: CGRect(x: 100, y: 100, width: 44, height: 44))
    host.addSubview(control)
    var writes = 0
    control.onPress = { writes += 1 }
    for distance in [1.0, 17, 20, 35] {
      let point = CGPoint(x: 122, y: 100 - distance)
      #expect(host.hitTest(point, with: nil) !== control)
      #expect(!control.point(inside: CGPoint(x: 22, y: -distance), with: nil))
    }
    #expect(host.hitTest(CGPoint(x: 122, y: 122), with: nil) === control)
    #expect(writes == 0)
    control.sendActions(for: .touchUpInside)
    #expect(writes == 1)
  }
}

@MainActor private final class PostControlUpdateSpy: BoundedPostControl {
  var imageUpdates = 0
  var titleUpdates = 0
  var sizeInvalidations = 0
  // Count the representable's calls separately from UIButton's internal invalidations.
  override func setImage(_ image: UIImage?, for state: UIControl.State) {
    imageUpdates += 1
    let invalidations = sizeInvalidations
    super.setImage(image, for: state)
    sizeInvalidations = invalidations
  }
  override func setTitle(_ title: String?, for state: UIControl.State) {
    titleUpdates += 1
    let invalidations = sizeInvalidations
    super.setTitle(title, for: state)
    sizeInvalidations = invalidations
  }
  override func invalidateIntrinsicContentSize() {
    sizeInvalidations += 1
    super.invalidateIntrinsicContentSize()
  }
  func resetCounts() {
    imageUpdates = 0
    titleUpdates = 0
    sizeInvalidations = 0
  }
}
