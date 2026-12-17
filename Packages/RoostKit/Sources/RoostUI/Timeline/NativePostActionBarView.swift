#if canImport(UIKit)
  import Foundation
  import RoostDomain
  import RoostIdentity
  import SwiftUI
  import UIKit

  /// Lightweight non-interactive or plain-button action item (Reply, Views, Share, count-only)
  /// used alongside `BoundedPostControl` inside `NativePostActionBarView`.
  @MainActor final class NativePlainActionItem: UIControl {
    private let iconView = UIImageView()
    private let countLabel = UILabel()
    private static let symbolConfig = UIImage.SymbolConfiguration(
      textStyle: PostActionBarGeometry.iconUIStyle)
    private static let countFont: UIFont = {
      let base = UIFont.preferredFont(
        forTextStyle: .footnote,
        compatibleWith: UITraitCollection(preferredContentSizeCategory: .large))
      let descriptor = base.fontDescriptor.addingAttributes([
        .featureSettings: [
          [
            UIFontDescriptor.FeatureKey.type: kNumberSpacingType,
            UIFontDescriptor.FeatureKey.selector: kMonospacedNumbersSelector,
          ]
        ]
      ])
      return UIFontMetrics(forTextStyle: .footnote).scaledFont(
        for: UIFont(descriptor: descriptor, size: base.pointSize))
    }()

    var contentAlignment: PostActionAlignment = .leading {
      didSet { if contentAlignment != oldValue { setNeedsLayout() } }
    }
    var onTap: (() -> Void)?
    var shareContextMenuProvider: (@MainActor () -> UIMenu?)?
    private var cachedSize: CGSize?
    private var isRTL = false

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .clear
      isAccessibilityElement = true

      iconView.contentMode = .center
      iconView.preferredSymbolConfiguration = Self.symbolConfig
      iconView.tintColor = UIColor(PostActionBar.iconColor)
      iconView.isUserInteractionEnabled = false
      addSubview(iconView)

      countLabel.font = Self.countFont
      countLabel.adjustsFontForContentSizeCategory = true
      countLabel.textColor = UIColor(PostActionBar.actionColor)
      countLabel.isUserInteractionEnabled = false
      addSubview(countLabel)

      addTarget(self, action: #selector(handleTap), for: .touchUpInside)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    func configure(
      symbol: String,
      visibleCount: String?,
      spokenCount: String?,
      tint: UIColor,
      alignment: PostActionAlignment,
      identifier: String?,
      accessibilityLabel: String?,
      interactive: Bool,
      isRTL: Bool,
      onTap: (() -> Void)?,
      shareMenuProvider: (@MainActor () -> UIMenu?)? = nil
    ) {
      self.contentAlignment = alignment
      self.isRTL = isRTL
      self.onTap = onTap
      self.shareContextMenuProvider = shareMenuProvider
      self.isUserInteractionEnabled = interactive || shareMenuProvider != nil
      self.accessibilityTraits = interactive ? .button : .staticText
      self.accessibilityIdentifier = identifier
      self.accessibilityLabel = accessibilityLabel
      self.accessibilityValue = spokenCount

      self.isContextMenuInteractionEnabled = shareMenuProvider != nil

      iconView.tintColor = tint
      let image = PostMenuUIKitBuilder.symbolImage(symbol)
      if iconView.image !== image {
        iconView.image = image
        cachedSize = nil
      }
      if countLabel.text != visibleCount {
        countLabel.text = visibleCount
        countLabel.isHidden = visibleCount == nil
        cachedSize = nil
      }
      setNeedsLayout()
    }

    func updateCount(visibleCount: String?, spokenCount: String?) {
      accessibilityValue = spokenCount
      if countLabel.text != visibleCount {
        countLabel.text = visibleCount
        countLabel.isHidden = visibleCount == nil
        cachedSize = nil
        setNeedsLayout()
      }
    }

    func measuredSize() -> CGSize {
      if let cachedSize { return cachedSize }
      let iconSize = iconView.sizeThatFits(CGSize(width: 44, height: 44))
      let textW: CGFloat =
        countLabel.isHidden
        ? 0
        : ceil(countLabel.sizeThatFits(CGSize(width: 240, height: 44)).width)
      let gap: CGFloat = textW > 0 ? PostActionBarGeometry.iconTitleGap : 0
      let width = max(PostActionBarGeometry.swiftUIMinimumDimension, iconSize.width + gap + textW)
      let height = PostActionBarGeometry.swiftUIMinimumDimension
      let size = CGSize(width: width, height: height)
      cachedSize = size
      return size
    }

    func prepareForReuse() {
      onTap = nil
      shareContextMenuProvider = nil
      cachedSize = nil
      countLabel.text = nil
      countLabel.isHidden = true
      accessibilityIdentifier = nil
      accessibilityLabel = nil
      accessibilityValue = nil
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      let iconSize = iconView.sizeThatFits(CGSize(width: 44, height: 44))
      let textSize: CGSize =
        countLabel.isHidden
        ? .zero
        : CGSize(
          width: ceil(countLabel.sizeThatFits(CGSize(width: bounds.width, height: 44)).width),
          height: ceil(countLabel.font.lineHeight))
      let gap: CGFloat = textSize.width > 0 ? PostActionBarGeometry.iconTitleGap : 0
      let contentW = iconSize.width + gap + textSize.width

      let leadingStart: CGFloat =
        switch contentAlignment {
        case .leading: 0
        case .center: (bounds.width - contentW) / 2
        case .trailing: bounds.width - contentW
        }

      iconView.frame = PostRowMetrics.mirroredRect(
        leadingX: leadingStart, y: (bounds.height - iconSize.height) / 2,
        width: iconSize.width, height: iconSize.height,
        containerWidth: bounds.width, isRTL: isRTL)
      if !countLabel.isHidden {
        countLabel.frame = PostRowMetrics.mirroredRect(
          leadingX: leadingStart + iconSize.width + gap,
          y: (bounds.height - textSize.height) / 2,
          width: textSize.width, height: textSize.height,
          containerWidth: bounds.width, isRTL: isRTL)
      }
    }

    @objc private func handleTap() {
      onTap?()
    }
    override func contextMenuInteraction(
      _ interaction: UIContextMenuInteraction,
      configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
      guard let provider = shareContextMenuProvider else { return nil }
      return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
        provider()
      }
    }
  }

  /// Native UIKit action bar reusing pre-created `BoundedPostControl` and `NativePlainActionItem`
  /// controls directly, consuming `PostActionBar.resolveActions` and `PostActionBarGeometry` as its
  /// single source of truth.
  @MainActor final class NativePostActionBarView: UIView {
    struct Callbacks {
      let openReply: (PostIdentity, ComposeContext) -> Void
      let openQuote: (PostIdentity, ComposeContext) -> Void
      let presentShare: (URL, UIView) -> Void
      let exportImage: (PostRowModel) -> Void
    }

    private let scrollView = UIScrollView()
    private let replyItem = NativePlainActionItem()
    private let repostControl = BoundedPostControl()
    private let likeControl = BoundedPostControl()
    private let bookmarkControl = BoundedPostControl()
    private let repostCountOnlyItem = NativePlainActionItem()
    private let likeCountOnlyItem = NativePlainActionItem()
    private let viewsItem = NativePlainActionItem()
    private let shareItem = NativePlainActionItem()

    private var activeViews: [UIView] = []
    private var lastTrailingWidth: CGFloat = 0
    private var overflowsHorizontally = false
    private var resolvedActions: [PostActionBar.ResolvedAction] = []
    private(set) var lastMeasurements: [PostRowLayout.ActionMeasurement] = []

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .clear

      scrollView.showsHorizontalScrollIndicator = false
      scrollView.showsVerticalScrollIndicator = false
      scrollView.isHidden = true
      addSubview(scrollView)

      for view in allPooledControls {
        view.isHidden = true
        addSubview(view)
      }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    private var allPooledControls: [UIView] {
      [
        replyItem, repostControl, likeControl, bookmarkControl,
        repostCountOnlyItem, likeCountOnlyItem, viewsItem, shareItem,
      ]
    }

    /// Configures all visible action controls from shared `PostActionBar` definitions and returns
    /// their exact measurements for `PostRowLayoutCalculator`.
    @discardableResult
    func configure(
      post: PostRowModel,
      preferences: PreferencesModel?,
      interactions: PostInteractionsModel?,
      confirmation: ActionConfirmation?,
      compose: ComposeOpener?,
      canExportImage: Bool,
      locale: Locale,
      isRTL: Bool,
      callbacks: Callbacks
    ) -> [PostRowLayout.ActionMeasurement] {
      let arrangement =
        preferences?.effectiveTimelineActionArrangement ?? TimelineActionArrangement.defaultValue
      let canInteract = post.id != nil && interactions?.available == true
      let actions = PostActionBar.resolveActions(
        for: post,
        arrangement: arrangement,
        showsReply: true,
        canCompose: compose != nil,
        canInteract: canInteract,
        countForAction: { action in
          interactions?.count(action, of: post) ?? post.counts[action.count]
        })
      resolvedActions = actions

      let countStyle = preferences?.countDisplay ?? .compact
      func formatCount(_ count: Int) -> String {
        ReadingCountFormat.string(count, style: countStyle, locale: locale)
      }

      let trailingAction = actions.count > 1 ? actions.last?.id : nil
      let allSet = Set(allPooledControls.map(ObjectIdentifier.init))
      var usedSet: Set<ObjectIdentifier> = []
      var orderedViews: [UIView] = []
      var measurements: [PostRowLayout.ActionMeasurement] = []
      orderedViews.reserveCapacity(actions.count)
      measurements.reserveCapacity(actions.count)

      for resolved in actions {
        let alignment: PostActionAlignment =
          resolved.id == trailingAction ? .trailing : .leading
        let view: UIView
        let size: CGSize
        let usesBounded: Bool

        switch resolved {
        case .replyInteractive(let id, let count):
          let visibleCount = count.flatMap { $0 == 0 ? nil : formatCount($0) }
          let context = ComposeContext(
            author: post.author?.username, text: post.text.map { String($0.characters) })
          replyItem.configure(
            symbol: "bubble.left",
            visibleCount: visibleCount,
            spokenCount: count.map(formatCount) ?? "",
            tint: UIColor(PostActionBar.iconColor),
            alignment: alignment,
            identifier: "reply",
            accessibilityLabel: String(localized: "Reply"),
            interactive: true,
            isRTL: isRTL,
            onTap: { callbacks.openReply(id, context) })
          view = replyItem
          size = replyItem.measuredSize()
          usesBounded = false

        case .replyCount(let count):
          replyItem.configure(
            symbol: "bubble.left",
            visibleCount: count == 0 ? nil : formatCount(count),
            spokenCount: formatCount(count),
            tint: UIColor(PostActionBar.iconColor),
            alignment: alignment,
            identifier: nil,
            accessibilityLabel: nil,
            interactive: false,
            isRTL: isRTL,
            onTap: nil)
          view = replyItem
          size = replyItem.measuredSize()
          usesBounded = false

        case .interactive(let action, let count):
          let control = boundedControl(for: action)
          configureBoundedControl(
            control,
            action: action,
            count: count,
            alignment: alignment,
            post: post,
            preferences: preferences,
            interactions: interactions,
            confirmation: confirmation,
            compose: compose,
            formatCount: formatCount)
          view = control
          size = control.intrinsicContentSize
          usesBounded = true

        case .countOnly(let action, let count):
          let item = action == .repost ? repostCountOnlyItem : likeCountOnlyItem
          item.configure(
            symbol: PostActionBar.systemImage(for: action),
            visibleCount: count == 0 ? nil : formatCount(count),
            spokenCount: formatCount(count),
            tint: UIColor(PostActionBar.iconColor),
            alignment: alignment,
            identifier: nil,
            accessibilityLabel: nil,
            interactive: false,
            isRTL: isRTL,
            onTap: nil)
          view = item
          size = item.measuredSize()
          usesBounded = false

        case .views(let count):
          viewsItem.configure(
            symbol: "chart.bar",
            visibleCount: count == 0 ? nil : formatCount(count),
            spokenCount: formatCount(count),
            tint: UIColor(PostActionBar.iconColor),
            alignment: alignment,
            identifier: "post-views",
            accessibilityLabel: nil,
            interactive: false,
            isRTL: isRTL,
            onTap: nil)
          view = viewsItem
          size = viewsItem.measuredSize()
          usesBounded = false

        case .share(let url):
          shareItem.configure(
            symbol: "square.and.arrow.up",
            visibleCount: nil,
            spokenCount: nil,
            tint: UIColor(PostActionBar.iconColor),
            alignment: alignment,
            identifier: "post-share",
            accessibilityLabel: String(localized: "Share post"),
            interactive: true,
            isRTL: isRTL,
            onTap: { [weak shareItem] in
              guard let source = shareItem else { return }
              callbacks.presentShare(url, source)
            },
            shareMenuProvider: { [weak shareItem] in
              var items: [UIAction] = [
                UIAction(
                  title: String(localized: "Share via…"),
                  image: PostMenuUIKitBuilder.symbolImage("square.and.arrow.up")
                ) { _ in
                  if let source = shareItem { callbacks.presentShare(url, source) }
                },
                UIAction(
                  title: String(localized: "Copy link"),
                  image: PostMenuUIKitBuilder.symbolImage("link")
                ) { _ in
                  ReadingClipboard.copy(url.absoluteString)
                },
              ]
              if canExportImage, post.available {
                let export = UIAction(
                  title: String(localized: "Share as Image"),
                  image: PostMenuUIKitBuilder.symbolImage("photo.on.rectangle.angled")
                ) { _ in
                  callbacks.exportImage(post)
                }
                export.accessibilityIdentifier = "post-share-image"
                items.append(export)
              }
              return UIMenu(title: "", children: items)
            })
          view = shareItem
          size = shareItem.measuredSize()
          usesBounded = false
        }

        usedSet.insert(ObjectIdentifier(view))
        view.isHidden = false
        orderedViews.append(view)
        measurements.append(
          PostRowLayout.ActionMeasurement(
            action: resolved.id, size: size, usesBoundedControl: usesBounded))
      }

      for unused in allPooledControls
      where allSet.contains(ObjectIdentifier(unused))
        && !usedSet.contains(ObjectIdentifier(unused))
      {
        unused.isHidden = true
      }

      activeViews = orderedViews
      lastMeasurements = measurements
      if let lastW = measurements.last?.size.width {
        lastTrailingWidth = max(lastTrailingWidth, lastW)
      }
      return measurements
    }

    /// Updates ONLY interactive `BoundedPostControl` states in place (called from `updateProperties`
    /// when `PostInteractionsModel` mutates) without rebuilding the row or restarting media.
    /// Returns `true` if any button's intrinsic width changed enough to require relayout.
    @discardableResult
    func updateInteractiveStatesOnly(
      post: PostRowModel,
      preferences: PreferencesModel?,
      interactions: PostInteractionsModel?,
      confirmation: ActionConfirmation?,
      compose: ComposeOpener?,
      locale: Locale
    ) -> Bool {
      let countStyle = preferences?.countDisplay ?? .compact
      func formatCount(_ count: Int) -> String {
        ReadingCountFormat.string(count, style: countStyle, locale: locale)
      }
      let trailingAction = resolvedActions.count > 1 ? resolvedActions.last?.id : nil
      var sizeChanged = false
      for (idx, resolved) in resolvedActions.enumerated() {
        let alignment: PostActionAlignment = resolved.id == trailingAction ? .trailing : .leading
        switch resolved {
        case .interactive(let action, _):
          let control = boundedControl(for: action)
          let oldSize = control.intrinsicContentSize
          let count = interactions?.count(action, of: post) ?? post.counts[action.count]
          configureBoundedControl(
            control,
            action: action,
            count: count,
            alignment: alignment,
            post: post,
            preferences: preferences,
            interactions: interactions,
            confirmation: confirmation,
            compose: compose,
            formatCount: formatCount)
          let newSize = control.intrinsicContentSize
          if abs(newSize.width - oldSize.width) > 0.5 || abs(newSize.height - oldSize.height) > 0.5
          {
            sizeChanged = true
            if idx < lastMeasurements.count {
              lastMeasurements[idx] = PostRowLayout.ActionMeasurement(
                action: resolved.id, size: newSize, usesBoundedControl: true)
            }
          }
        case .replyInteractive:
          let count = post.counts[.replies]
          let visibleCount = count.flatMap { $0 == 0 ? nil : formatCount($0) }
          if updatePlainCount(
            replyItem, visibleCount: visibleCount, spokenCount: count.map(formatCount) ?? "",
            at: idx, action: resolved.id)
          {
            sizeChanged = true
          }
        case .replyCount:
          let count = post.counts[.replies] ?? 0
          let visibleCount = count == 0 ? nil : formatCount(count)
          if updatePlainCount(
            replyItem, visibleCount: visibleCount, spokenCount: formatCount(count),
            at: idx, action: resolved.id)
          {
            sizeChanged = true
          }
        case .countOnly(let action, _):
          let item = action == .repost ? repostCountOnlyItem : likeCountOnlyItem
          let count = interactions?.count(action, of: post) ?? post.counts[action.count] ?? 0
          let visibleCount = count == 0 ? nil : formatCount(count)
          if updatePlainCount(
            item, visibleCount: visibleCount, spokenCount: formatCount(count),
            at: idx, action: resolved.id)
          {
            sizeChanged = true
          }
        case .views:
          let count = post.counts[.views] ?? 0
          let visibleCount = count == 0 ? nil : formatCount(count)
          if updatePlainCount(
            viewsItem, visibleCount: visibleCount, spokenCount: formatCount(count),
            at: idx, action: resolved.id)
          {
            sizeChanged = true
          }
        case .share:
          break
        }
      }
      return sizeChanged
    }

    private func updatePlainCount(
      _ item: NativePlainActionItem,
      visibleCount: String?,
      spokenCount: String?,
      at idx: Int,
      action: TimelinePostAction
    ) -> Bool {
      let oldSize = item.measuredSize()
      item.updateCount(visibleCount: visibleCount, spokenCount: spokenCount)
      let newSize = item.measuredSize()
      if abs(newSize.width - oldSize.width) > 0.5 || abs(newSize.height - oldSize.height) > 0.5 {
        if idx < lastMeasurements.count {
          lastMeasurements[idx] = PostRowLayout.ActionMeasurement(
            action: action, size: newSize, usesBoundedControl: false)
        }
        return true
      }
      return false
    }

    func applyLayout(
      itemFrames: [CGRect],
      overflowsHorizontally: Bool,
      contentWidth: CGFloat
    ) {
      self.overflowsHorizontally = overflowsHorizontally
      scrollView.isHidden = !overflowsHorizontally
      if overflowsHorizontally {
        scrollView.frame = bounds
        scrollView.contentSize = CGSize(width: contentWidth, height: bounds.height)
        for (view, frame) in zip(activeViews, itemFrames) {
          if view.superview !== scrollView { scrollView.addSubview(view) }
          view.frame = frame
        }
      } else {
        for (view, frame) in zip(activeViews, itemFrames) {
          if view.superview !== self { addSubview(view) }
          view.frame = frame
        }
      }
    }

    func prepareForReuse() {
      lastTrailingWidth = 0
      resolvedActions = []
      lastMeasurements = []
      activeViews = []
      overflowsHorizontally = false
      scrollView.isHidden = true
      scrollView.contentOffset = .zero
      repostControl.prepareForReuse()
      likeControl.prepareForReuse()
      bookmarkControl.prepareForReuse()
      replyItem.prepareForReuse()
      repostCountOnlyItem.prepareForReuse()
      likeCountOnlyItem.prepareForReuse()
      viewsItem.prepareForReuse()
      shareItem.prepareForReuse()
      for view in allPooledControls {
        view.isHidden = true
      }
    }

    private func boundedControl(for action: PostAction) -> BoundedPostControl {
      switch action {
      case .repost: repostControl
      case .like: likeControl
      case .bookmark: bookmarkControl
      }
    }

    private func configureBoundedControl(
      _ control: BoundedPostControl,
      action: PostAction,
      count: Int?,
      alignment: PostActionAlignment,
      post: PostRowModel,
      preferences: PreferencesModel?,
      interactions: PostInteractionsModel?,
      confirmation: ActionConfirmation?,
      compose: ComposeOpener?,
      formatCount: (Int) -> String
    ) {
      let pending = interactions?.isPending(action, of: post) == true
      let unknown = interactions?.isUnknown(action, of: post) == true
      let checking = interactions?.isChecking(action, of: post) == true
      let selected = interactions?.isOn(action, of: post) ?? post.viewer[action.field] ?? false
      let status: String? =
        pending
        ? String(localized: "Waiting for X to confirm")
        : unknown ? String(localized: "Result unknown") : nil
      let tintShown =
        unknown
        ? PostActionBar.unknownTint
        : selected ? PostActionBar.tint(for: action) : PostActionBar.iconColor
      let visibleCount = count.flatMap { $0 == 0 ? nil : formatCount($0) }
      let spokenCount = count.map(formatCount)
      let name = PostActionBar.actionName(action, selected: selected)

      control.contentStyle = .action
      control.horizontalPadding = 0
      control.contentAlignment = alignment
      control.titleSize = nil
      control.pressFeedback =
        preferences?.haptics != false && action != .repost && !unknown
        && !(action == .like && preferences?.confirmLike == true)
      control.setMenu(
        action == .repost
          ? PostActionBar.repostChoices(for: post, interactions: interactions, compose: compose)
          : nil)
      control.onPress = {
        guard let interactions, action != .repost else { return }
        interactions.requestToggle(
          action, of: post, confirmation: confirmation,
          required: preferences?.confirmLike == true)
      }
      let enabled = !(pending || checking)
      if control.isEnabled != enabled { control.isEnabled = enabled }
      if control.isSelected != selected { control.setSelectedState(selected) }
      let symbolChanged = control.setSymbol(
        selected ? PostActionBar.onImage(for: action) : PostActionBar.systemImage(for: action),
        emphasized: selected)
      let titleChanged = control.title(for: .normal) != visibleCount
      if titleChanged { control.setTitle(visibleCount, for: .normal) }
      if symbolChanged || titleChanged { control.invalidateIntrinsicContentSize() }
      control.setTint(tintShown)
      control.setPending(pending || checking)
      control.setBadge(unknown ? "questionmark.circle.fill" : nil)
      control.accessibilityIdentifier = "post-" + action.rawValue
      control.accessibilityLabel = name
      let spoken = [visibleCount ?? spokenCount, status].compactMap { $0 }
      control.accessibilityValue = spoken.isEmpty ? nil : spoken.joined(separator: ", ")
    }
  }
#endif
