import RoostDomain
import RoostIdentity
import RoostText
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

/// UIKit halves of the motion rules: a slow like or bookmark only dims a little and late, a
/// picture from the network fades in, and a row whose height changes in place moves the rows
/// below it while what is above the screen keeps the screen still.
@Suite(.serialized)
@MainActor
struct MotionUIKitTests {
  private let account = AccountRef(id: AccountID(userID: "motion-uikit"), sessionGeneration: 1)

  @Test func slowWriteDimsLateWithoutMarkOrPulseAndKeepsTheChoice() async throws {
    let control = BoundedPostControl()
    control.contentStyle = .action
    control.setSelectedState(true)
    _ = control.setSymbol("heart.fill", emphasized: true)
    control.setPending(true)
    // At once: the reader's choice stays as it is and only further presses stop.
    #expect(control.alpha == 1)
    #expect(control.isEnabled)
    #expect(!control.isUserInteractionEnabled)
    try await Task.sleep(for: BoundedPostControl.pendingDelay + .milliseconds(200))
    #expect(abs(control.alpha - BoundedPostControl.pendingAlpha) < 0.01)
    let marks = control.subviews.compactMap { $0 as? UIImageView }
      .filter { $0 !== control.imageView && $0.image != nil && !$0.isHidden }
    #expect(marks.isEmpty)
    control.setPending(false)
    #expect(control.isUserInteractionEnabled)
  }

  @Test func countChangesSetAtOnceWithoutAPress() {
    let control = BoundedPostControl()
    control.contentStyle = .action
    #expect(control.setCount("12"))
    #expect(control.titleLabel?.layer.animation(forKey: "reading.count") == nil)
    #expect(!control.setCount("12"))
  }

  /// A picture from the network fades into an empty view, Reduce Motion or not; one from a cache,
  /// or one replacing a picture already shown, is set at once.
  @Test func loadedPictureFadesOnlyFromTheNetworkIntoAnEmptyView() {
    // Core Animation files a transition under its own key, whatever key it was added with.
    func fade(_ view: UIView) -> CATransition? {
      (view.layer.animationKeys() ?? []).lazy
        .compactMap { view.layer.animation(forKey: $0) as? CATransition }.first
    }
    let picture = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { _ in }
    let cached = UIImageView()
    cached.showLoaded(picture, fromNetwork: false)
    #expect(cached.image === picture)
    #expect(fade(cached) == nil)

    let fresh = UIImageView()
    fresh.showLoaded(picture, fromNetwork: true)
    #expect(fresh.image === picture)
    #expect(fresh.alpha == 1)
    #expect(fade(fresh)?.type == .fade)
    #expect(fade(fresh)?.duration == ReadingStyle.fadeDuration)

    let sharper = UIImageView(image: picture)
    sharper.showLoaded(picture, fromNetwork: true)
    #expect(fade(sharper) == nil)
  }

  /// AVKit's player watches every touch on the video with a recognizer that does not cancel
  /// touches and prevents every recognizer outside it, which kept a video page from closing
  /// with a drag. Such a watcher inside the gallery page cannot stop the gallery's drag; a
  /// recognizer that claims the touches, or a watcher outside the page, still can.
  @Test func galleryDragToDismissIsNotStoppedByAWatcherInsideThePage() {
    let page = UIView()
    let player = UIView()
    page.addSubview(player)
    let pan = GalleryDismissPanGestureRecognizer()
    page.addGestureRecognizer(pan)

    let watcher = UIGestureRecognizer()
    watcher.cancelsTouchesInView = false
    player.addGestureRecognizer(watcher)
    #expect(!pan.canBePrevented(by: watcher))

    let tap = UITapGestureRecognizer()
    player.addGestureRecognizer(tap)
    #expect(pan.canBePrevented(by: tap))

    let outside = UIView()
    let outsideWatcher = UIGestureRecognizer()
    outsideWatcher.cancelsTouchesInView = false
    outside.addGestureRecognizer(outsideWatcher)
    #expect(pan.canBePrevented(by: outsideWatcher))

    let ownWatcher = UIGestureRecognizer()
    ownWatcher.cancelsTouchesInView = false
    page.addGestureRecognizer(ownWatcher)
    #expect(pan.canBePrevented(by: ownWatcher))
  }

  /// A post editor that shrinks back into the New post button closes only once the keyboard
  /// it lowered has gone, and at once when no keyboard was on screen.
  @Test func composerClosesOnceTheKeyboardHasFallen() async {
    let clock = ContinuousClock()
    var start = clock.now
    await ComposerKeyboardHandoff.resign({})
    #expect(clock.now - start < .milliseconds(400))

    start = clock.now
    let center = NotificationCenter.default
    await ComposerKeyboardHandoff.resign {
      center.post(name: UIResponder.keyboardWillHideNotification, object: nil)
      Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(250))
        center.post(name: UIResponder.keyboardDidHideNotification, object: nil)
      }
    }
    let waited = clock.now - start
    #expect(waited >= .milliseconds(240))
    #expect(waited < .milliseconds(600))

    start = clock.now
    await ComposerKeyboardHandoff.resign(
      { center.post(name: UIResponder.keyboardWillHideNotification, object: nil) },
      limit: .milliseconds(300))
    #expect(clock.now - start >= .milliseconds(290))
  }

  private struct PresentedEditor: View {
    let waits: Bool
    @State private var text = ""
    @State private var selection = TextOffsets(0, 0)
    @State private var isComposing = false
    var body: some View {
      ComposerTextEditor(
        text: $text, selection: $selection, isComposing: $isComposing,
        focusesAfterPresentation: waits, tracksCaret: false, identifier: "presented-editor")
    }
  }

  private func firstEditor(in view: UIView) -> UITextView? {
    if let editor = view as? UITextView { return editor }
    return view.subviews.lazy.compactMap { self.firstEditor(in: $0) }.first
  }

  /// A post editor growing out of the New post button takes the keyboard once its page has
  /// grown, not while the page is still on its way; an ordinary sheet takes it at once.
  @Test func zoomedEditorTakesTheKeyboardAfterItsPageHasGrown() async throws {
    #expect(try await presentEditor(waits: true) == (duringTransition: false, after: true))
    #expect(try await presentEditor(waits: false) == (duringTransition: true, after: true))
  }

  private func presentEditor(waits: Bool) async throws -> (duringTransition: Bool, after: Bool) {
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let root = UIViewController()
    window.rootViewController = root
    window.makeKeyAndVisible()
    defer {
      root.dismiss(animated: false)
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await nextNativeFrame()
    let sheet = UIHostingController(rootView: PresentedEditor(waits: waits))
    root.present(sheet, animated: true)
    var duringTransition = false
    var frames = 0
    while sheet.isBeingPresented || sheet.transitionCoordinator != nil, frames < 120 {
      if firstEditor(in: sheet.view)?.isFirstResponder == true { duringTransition = true }
      try await nextNativeFrame()
      frames += 1
    }
    try await nextNativeFrame()
    let editor = firstEditor(in: sheet.view)
    let after = editor?.isFirstResponder == true
    editor?.resignFirstResponder()
    return (duringTransition, after)
  }

  private final class Source: NSObject, UICollectionViewDataSource {
    let count: Int
    init(count: Int) { self.count = count }
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int)
      -> Int
    { count }
    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath)
      -> UICollectionViewCell
    {
      collectionView.dequeueReusableCell(withReuseIdentifier: "cell", for: indexPath)
    }
  }

  @Test func heightChangeAboveTheScreenKeepsItStillAndOnScreenPushesRowsBelow() throws {
    let query = QueryIdentity(account: account.id, timeline: .home, sort: "latest")
    let ids = (0..<20).map {
      TimelineListItemID.row(.entry(EntryIdentity(query: query, entryID: "\($0)")))
    }
    let layout = TimelineCollectionLayout()
    layout.itemIDForIndexPath = { ids[$0.item] }
    let source = Source(count: ids.count)
    let collectionView = UICollectionView(
      frame: CGRect(x: 0, y: 0, width: 400, height: 800), collectionViewLayout: layout)
    collectionView.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "cell")
    collectionView.dataSource = source
    collectionView.layoutIfNeeded()
    let rowHeight = try #require(layout.frame(for: ids[0])).height

    // Row 3 is mostly above the visible top: its growth keeps what is on screen in place.
    collectionView.contentOffset = CGPoint(x: 0, y: rowHeight * 4 - 20)
    let above = try #require(
      layout.heightChangeContext(rowHeight + 60, for: ids[3], at: IndexPath(item: 3, section: 0)))
    #expect(above.compensatesOffset)
    #expect(above.context.contentOffsetAdjustment.y == 60)

    // Row 6 is on screen: its top stays and the rows below move by the change.
    let belowBefore = try #require(layout.frame(for: ids[7])).minY
    let onScreen = try #require(
      layout.heightChangeContext(rowHeight + 40, for: ids[6], at: IndexPath(item: 6, section: 0)))
    #expect(!onScreen.compensatesOffset)
    #expect(try #require(layout.frame(for: ids[7])).minY == belowBefore + 40)

    // No change, no context.
    #expect(
      layout.heightChangeContext(rowHeight + 40, for: ids[6], at: IndexPath(item: 6, section: 0))
        == nil)
    _ = source
  }
}

@Suite
@MainActor
struct PageStatusBarStackTests {
  private func height(of rows: CGFloat) -> CGFloat {
    let host = UIHostingController(
      rootView: PageStatusBarStack { Color.clear.frame(height: rows) })
    return host.sizeThatFits(in: CGSize(width: 400, height: 700)).height
  }

  @Test func takesItsRowsHeightFromTheFirstFrameUpToTheCap() {
    #expect(abs(height(of: 60) - 60) < 1)
    #expect(abs(height(of: 400) - PageStatusBarStack<EmptyView>.maximumHeight) < 1)
  }
}
