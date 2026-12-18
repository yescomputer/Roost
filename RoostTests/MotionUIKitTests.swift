import RoostDomain
import RoostIdentity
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
