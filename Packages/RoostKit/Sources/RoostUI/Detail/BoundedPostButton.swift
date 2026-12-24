#if canImport(UIKit)
  import SwiftUI
  import Symbols
  import UIKit

  /// UIKit handles this control only inside its visible bounds. SwiftUI's automatic nearby
  /// button targeting must not turn a tap intended for a post into an accidental write.
  struct BoundedPostButton: UIViewRepresentable {
    enum ContentStyle { case action, reading }
    typealias ContentAlignment = PostActionAlignment
    let count: String?
    let image: String?
    let tint: Color
    let pending: Bool
    let selected: Bool
    let identifier: String
    var name: String? = nil
    var contentStyle = ContentStyle.action
    var horizontalPadding: CGFloat = 0
    var contentAlignment = ContentAlignment.center
    /// A reading link set within a line of text takes that text's size, not the count font.
    var titleSize: CGFloat? = nil
    /// What VoiceOver reads when the visible count is left out, such as a known zero.
    var spokenCount: String? = nil
    /// What VoiceOver adds after the count, such as a change still waiting for X.
    var status: String? = nil
    /// A switch (like, bookmark, repost) plays a light tap when pressed, or for a repost when
    /// its choice is made; nothing else about it taps.
    var pressFeedback = false
    /// A selected action draws its symbol heavier, so it differs from an unselected one in
    /// shape and weight, not only in color.
    var emphasized = false
    /// A small mark on the symbol's corner, such as a result that is still unknown.
    var badge: String? = nil
    /// The title takes the tint as the symbol does, as on a control laid over media; action bar
    /// counts stay a step quieter than their symbols.
    var tintsTitle = false
    /// Choices the control offers as a native menu, on a tap and on a long press alike; the
    /// control keeps its exact bounds.
    var menu: [BoundedPostMenuItem]? = nil
    let action: () -> Void

    func makeUIView(context: Context) -> BoundedPostControl {
      let bucket = BoundedPostControlPool.bucket(contentStyle: contentStyle, identifier: identifier)
      if let pool = context.environment.postContext.actionButtonPool {
        return pool.dequeue(bucket: bucket)
      }
      let created = BoundedPostControl()
      created.poolBucket = bucket
      return created
    }
    func sizeThatFits(
      _ proposal: ProposedViewSize, uiView: BoundedPostControl, context: Context
    ) -> CGSize? {
      uiView.intrinsicContentSize
    }
    func updateUIView(_ view: BoundedPostControl, context: Context) {
      view.owningPool = context.environment.postContext.actionButtonPool
      update(view, isEnabled: context.environment.isEnabled)
    }
    func update(_ view: BoundedPostControl, isEnabled: Bool) {
      view.poolBucket = BoundedPostControlPool.bucket(
        contentStyle: contentStyle, identifier: identifier)
      view.onPress = action
      view.contentStyle = contentStyle
      view.horizontalPadding = horizontalPadding
      view.contentAlignment = contentAlignment
      view.titleSize = titleSize
      view.pressFeedback = pressFeedback
      view.tintsTitle = tintsTitle
      view.setMenu(menu)
      if view.isEnabled != isEnabled { view.isEnabled = isEnabled }
      if view.isSelected != selected { view.setSelectedState(selected) }
      let symbolChanged = view.setSymbol(image, emphasized: emphasized)
      let titleChanged = view.setCount(count)
      if symbolChanged || titleChanged { view.invalidateIntrinsicContentSize() }
      view.setTint(tint)
      view.setPending(pending)
      view.setBadge(badge)
      view.accessibilityIdentifier = identifier
      view.accessibilityLabel = name
      let spoken = [spokenCount ?? count, status].compactMap { $0 }
      view.accessibilityValue =
        name == nil || spoken.isEmpty ? nil : spoken.joined(separator: ", ")
    }
    static func dismantleUIView(_ view: BoundedPostControl, coordinator: ()) {
      let pool = view.owningPool
      view.prepareForReuse()
      pool?.recycle(view)
    }
  }

  /// Controller-owned main-actor reuse pool so hosted collection cells recycle warmed
  /// `BoundedPostControl` instances (with font, trait observers, symbol, and `UIMenu` structure
  /// intact) instead of allocating new `UIButton`s on every cell reuse, and release all pooled
  /// controls when the owning collection controller tears down.
  @MainActor final class BoundedPostControlPool {
    private static let maxPerBucket = 16
    private static let maxTotal = 64
    private var buckets: [String: [BoundedPostControl]] = [:]
    private var totalCount = 0
    private var closed = false
    private var memoryObserver: (any NSObjectProtocol)?

    static func bucket(contentStyle: BoundedPostButton.ContentStyle, identifier: String) -> String {
      contentStyle == .reading ? "reading" : identifier
    }

    init() {
      memoryObserver = NotificationCenter.default.addObserver(
        forName: UIApplication.didReceiveMemoryWarningNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated { self?.drain() }
      }
    }

    isolated deinit {
      if let observer = memoryObserver {
        NotificationCenter.default.removeObserver(observer)
      }
      buckets.removeAll(keepingCapacity: false)
    }

    func dequeue(bucket: String) -> BoundedPostControl {
      while var list = buckets[bucket], !list.isEmpty {
        let candidate = list.removeLast()
        buckets[bucket] = list.isEmpty ? nil : list
        totalCount = max(0, totalCount - 1)
        if candidate.superview == nil && candidate.window == nil {
          candidate.poolBucket = bucket
          candidate.owningPool = self
          return candidate
        }
      }
      let created = BoundedPostControl()
      created.poolBucket = bucket
      created.owningPool = self
      return created
    }

    func recycle(_ control: BoundedPostControl) {
      guard !closed, totalCount < Self.maxTotal else { return }
      let bucket = control.poolBucket
      var list = buckets[bucket] ?? []
      guard list.count < Self.maxPerBucket else { return }
      list.append(control)
      buckets[bucket] = list
      totalCount += 1
    }

    func drain() {
      buckets.removeAll(keepingCapacity: false)
      totalCount = 0
    }

    func close() {
      closed = true
      drain()
    }
  }

  class BoundedPostControl: UIButton {
    /// Without a title size (a media tile's play control) the symbol takes the body style; a
    /// post action takes `PostActionBarGeometry`'s size beside its count.
    private static let symbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body)
    /// A reading link's symbol is as quiet as its title beside it.
    private static let readingConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote)
    private static let emphasizedConfiguration = UIImage.SymbolConfiguration(textStyle: .body)
      .applying(UIImage.SymbolConfiguration(weight: .bold))
    /// Counts keep one width per digit, so a changing number does not shift its neighbours.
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
    /// A write that X answers quickly never shows a waiting state; a slow one dims after this,
    /// to `pendingAlpha`.
    static let pendingDelay: Duration = .milliseconds(600)
    static let pendingAlpha: CGFloat = 0.6
    /// How long after a press the control's changes count as the press's own (the new state,
    /// then X's answer or a rollback) and animate; a refresh or a reuse never does.
    private static let pressWindow: Duration = .seconds(30)
    private static let actionTitleColor = UIColor.label.withAlphaComponent(0.7)
    private static var symbolImageCache: [String: UIImage] = [:]
    private static func cachedSymbolImage(_ name: String) -> UIImage? {
      if let cached = symbolImageCache[name] { return cached }
      guard let image = UIImage(systemName: name) else { return nil }
      if symbolImageCache.count > 64 { symbolImageCache.removeAll(keepingCapacity: true) }
      symbolImageCache[name] = image
      return image
    }
    private static let minimumDimension = PostActionBarGeometry.boundedMinimumDimension
    var poolBucket = ""
    weak var owningPool: BoundedPostControlPool?
    private var symbol: String?
    private var symbolContentStyle = BoundedPostButton.ContentStyle.action
    private var emphasized = false
    private var color: Color?
    private var badgeName: String?
    private lazy var badgeView: UIImageView = {
      let view = UIImageView()
      view.isUserInteractionEnabled = false
      view.isAccessibilityElement = false
      view.isHidden = true
      addSubview(view)
      return view
    }()
    private var menuSignature: [String]?
    private var menuHandlers: [() -> Void] = []
    private var menuToggles: [Bool] = []
    var onPress: (() -> Void)?
    var pressFeedback = false
    var tintsTitle = false
    private var pendingDim: Task<Void, Never>?
    private var pending = false
    /// The last press; see `pressWindow`.
    private var pressedAt: ContinuousClock.Instant?
    /// Set when a press turns the control on; the new symbol bounces once it is in place.
    private var bouncesNextSymbol = false
    private lazy var haptic = ReadingHapticGenerator(.press, view: self)
    private var animatesPressChange: Bool {
      contentStyle == .action
        && pressedAt.map { ContinuousClock.now - $0 < Self.pressWindow } == true
    }
    var contentAlignment = BoundedPostButton.ContentAlignment.center {
      didSet {
        guard contentAlignment != oldValue else { return }
        updateHorizontalAlignment()
      }
    }
    private func updateHorizontalAlignment() {
      let alignment = contentStyle == .reading ? .leading : contentAlignment
      contentHorizontalAlignment =
        switch alignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
      setNeedsLayout()
    }
    var contentStyle = BoundedPostButton.ContentStyle.action {
      didSet {
        guard contentStyle != oldValue else { return }
        updateHorizontalAlignment()
        // Reading links (translation, edit history) sit beside text that grows at accessibility
        // sizes; their symbol grows with it. Action bar symbols keep the bar on one line.
        adjustsImageSizeForAccessibilityContentSizeCategory = contentStyle == .reading
        updateTitleFont()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
      }
    }
    var horizontalPadding: CGFloat = 0 {
      didSet {
        if horizontalPadding != oldValue { invalidateIntrinsicContentSize() }
      }
    }
    /// The size of the post text beside the control (`ReadingTypography`): a count keeps digits
    /// of one width at that size, and a reading link and its symbol take it as they are.
    var titleSize: CGFloat? {
      didSet {
        guard titleSize != oldValue else { return }
        updateTitleFont()
        if let symbol {
          self.symbol = nil
          _ = setSymbol(symbol, emphasized: emphasized)
        }
        invalidateIntrinsicContentSize()
        setNeedsLayout()
      }
    }
    private func updateTitleFont() {
      titleLabel?.font =
        titleSize.map {
          contentStyle == .action
            ? UIFont.monospacedDigitSystemFont(ofSize: $0, weight: .regular)
            : UIFont.systemFont(ofSize: $0)
        } ?? Self.countFont
    }
    override init(frame: CGRect) {
      super.init(frame: frame)
      addTarget(self, action: #selector(press), for: .touchUpInside)
      addTarget(self, action: #selector(prepareFeedback), for: .touchDown)
      setContentHuggingPriority(.required, for: .horizontal)
      setContentCompressionResistancePriority(.required, for: .horizontal)
      // Keep fixed styling out of row updates. Accessing imageView there can force
      // UIButton to lay out its legacy visual provider synchronously.
      setTitleColor(Self.actionTitleColor, for: .normal)
      titleLabel?.font = Self.countFont
      titleLabel?.adjustsFontForContentSizeCategory = true
      setPreferredSymbolConfiguration(Self.symbolConfiguration, forImageIn: .normal)
      registerForTraitChanges([
        UITraitPreferredContentSizeCategory.self, UITraitLegibilityWeight.self,
      ]) { (control: BoundedPostControl, _: UITraitCollection) in
        control.invalidateIntrinsicContentSize()
      }
    }
    required init?(coder: NSCoder) { super.init(coder: coder) }
    deinit { pendingDim?.cancel() }
    private var reduceMotion: Bool { unsafe UIAccessibility.isReduceMotionEnabled }
    /// The icon shrinks slightly under the finger; the control's bounds never move.
    override var isHighlighted: Bool {
      didSet {
        guard isHighlighted != oldValue, contentStyle == .action, !reduceMotion,
          let imageView
        else { return }
        let pressed = isHighlighted
        UIView.animate(ReadingStyle.press) {
          imageView.transform = pressed ? CGAffineTransform(scaleX: 0.88, y: 0.88) : .identity
        }
      }
    }
    /// Call before `setSymbol`: a press that turns the control on bounces the new symbol once
    /// it is in place (`setSymbol`); a refresh, a rollback or another page's change does not.
    func setSelectedState(_ selected: Bool) {
      isSelected = selected
      bouncesNextSymbol = selected && animatesPressChange && !reduceMotion
    }
    /// The control stops taking presses at once and keeps showing the reader's choice. Only
    /// when X is slow to answer does it dim a little, with `fade`: no mark, no pulse. A refusal
    /// returns it to what X last confirmed, and the scene's notice says why.
    func setPending(_ value: Bool) {
      guard value != pending else { return }
      pending = value
      isUserInteractionEnabled = !value
      pendingDim?.cancel()
      pendingDim = nil
      if value {
        pendingDim = Task { @MainActor [weak self] in
          try? await Task.sleep(for: Self.pendingDelay)
          guard let self, !Task.isCancelled, self.pending else { return }
          UIView.animate(ReadingStyle.fade) { self.alpha = Self.pendingAlpha }
        }
      } else if alpha != 1 {
        UIView.animate(ReadingStyle.fade) { self.alpha = 1 }
      }
    }
    func setBadge(_ name: String?) {
      guard badgeName != name else { return }
      badgeName = name
      updateBadge()
    }
    private func updateBadge() {
      guard let name = badgeName else {
        if badgeView.image != nil {
          badgeView.image = nil
          badgeView.isHidden = true
        }
        return
      }
      let mark = UIColor(color ?? .secondary)
      badgeView.image = UIImage(
        systemName: name,
        withConfiguration: UIImage.SymbolConfiguration(textStyle: .caption2)
          .applying(UIImage.SymbolConfiguration(weight: .bold))
          .applying(UIImage.SymbolConfiguration(paletteColors: [.systemBackground, mark])))
      badgeView.sizeToFit()
      badgeView.isHidden = false
      setNeedsLayout()
    }
    func prepareForReuse() {
      owningPool = nil
      onPress = nil
      menuHandlers = []
      menuToggles = []
      pressedAt = nil
      bouncesNextSymbol = false
      pressFeedback = false
      tintsTitle = false
      pending = false
      pendingDim?.cancel()
      pendingDim = nil
      isUserInteractionEnabled = true
      setBadge(nil)
      if isSelected { isSelected = false }
      if !isEnabled { isEnabled = true }
      if isHighlighted { isHighlighted = false }
      alpha = 1
      imageView?.transform = .identity
      imageView?.removeAllSymbolEffects()
      accessibilityIdentifier = nil
      accessibilityLabel = nil
      accessibilityValue = nil
    }
    func setSymbol(_ name: String?, emphasized: Bool = false) -> Bool {
      guard symbol != name || self.emphasized != emphasized || symbolContentStyle != contentStyle
      else { return false }
      symbol = name
      self.emphasized = emphasized
      symbolContentStyle = contentStyle
      setPreferredSymbolConfiguration(
        contentStyle == .reading
          ? titleSize.map { UIImage.SymbolConfiguration(font: .systemFont(ofSize: $0)) }
            ?? Self.readingConfiguration
          : titleSize.map {
            PostActionBarGeometry.symbolConfiguration(metadataSize: $0, selected: emphasized)
          } ?? (emphasized ? Self.emphasizedConfiguration : Self.symbolConfiguration),
        forImageIn: .normal)
      let previous = currentImage
      let image = name.flatMap { Self.cachedSymbolImage($0) }
      setImage(image, for: .normal)
      if animatesPressChange, let imageView, let previous, let image, previous !== image {
        // The reader's press (or X's refusal of it): the color fades and, unless motion is
        // reduced, the symbol replaces itself and then, turning on, bounces, as X's heart does.
        imageView.crossfadeNextDraw()
        if !reduceMotion {
          imageView.image = previous
          imageView.setSymbolImage(image, contentTransition: .replace)
        }
        if bouncesNextSymbol {
          imageView.addSymbolEffect(.bounce, options: .nonRepeating)
        }
      }
      bouncesNextSymbol = false
      return true
    }
    /// The count beside an action. A change the reader's press made rolls in, up for a rise and
    /// down for a fall, or fades under Reduce Motion; any other change is set at once.
    func setCount(_ count: String?) -> Bool {
      guard title(for: .normal) != count else { return false }
      if animatesPressChange, let titleLabel {
        let transition = CATransition()
        transition.duration = ReadingStyle.fadeDuration
        transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        if reduceMotion {
          transition.type = .fade
        } else {
          transition.type = .push
          transition.subtype = isSelected ? .fromBottom : .fromTop
          titleLabel.clipsToBounds = true
        }
        titleLabel.layer.add(transition, forKey: "reading.count")
      }
      setTitle(count, for: .normal)
      return true
    }
    /// Rebuilt only when what it shows changes; the latest actions always run.
    func setMenu(_ items: [BoundedPostMenuItem]?) {
      menuHandlers = items?.map(\.perform) ?? []
      menuToggles = items?.map(\.toggles) ?? []
      let signature = items?.map {
        [$0.title, $0.image, $0.subtitle ?? "", $0.identifier ?? "", $0.disabled ? "1" : "0"]
          .joined(separator: "\u{1F}")
      }
      guard signature != menuSignature else { return }
      menuSignature = signature
      guard let items else {
        menu = nil
        showsMenuAsPrimaryAction = false
        return
      }
      menu = UIMenu(
        children: items.enumerated().map { index, item in
          let choice = UIAction(
            title: item.title, subtitle: item.subtitle, image: Self.cachedSymbolImage(item.image),
            attributes: item.disabled ? .disabled : []
          ) { [weak self] _ in self?.choose(index) }
          choice.accessibilityIdentifier = item.identifier
          return choice
        })
      showsMenuAsPrimaryAction = true
    }
    private func choose(_ index: Int) {
      guard menuHandlers.indices.contains(index) else { return }
      pressedAt = .now
      if pressFeedback, menuToggles[index] { haptic.play() }
      menuHandlers[index]()
    }
    func setTint(_ tint: Color) {
      if color != tint {
        color = tint
        tintColor = UIColor(tint)
      }
      // The colour itself, not `tintColor`: under a sheet UIKit dims that to gray, and a title
      // set then would stay gray after the sheet closed.
      let titleTint =
        contentStyle == .reading || tintsTitle
          || symbol == nil ? UIColor(tint) : Self.actionTitleColor
      if titleColor(for: .normal) != titleTint { setTitleColor(titleTint, for: .normal) }
    }
    /// UIButton measures its title and symbol from scratch on every request, and SwiftUI asks
    /// for every proposal and every row pass. The size holds until something the button shows
    /// changes: each such change here, UIKit's own title and image updates, and text size or
    /// weight trait changes all invalidate the intrinsic size.
    private var measuredSize: CGSize?
    override func invalidateIntrinsicContentSize() {
      measuredSize = nil
      super.invalidateIntrinsicContentSize()
    }
    override var intrinsicContentSize: CGSize {
      if let measuredSize { return measuredSize }
      let size = super.intrinsicContentSize
      let gap: CGFloat =
        currentTitle != nil && (contentStyle == .action || currentImage != nil) ? 4 : 0
      let measured = CGSize(
        width: max(
          Self.minimumDimension, size.width + gap + horizontalPadding * 2),
        height: max(Self.minimumDimension, size.height))
      measuredSize = measured
      return measured
    }
    /// Reading content starts at the control's leading edge. Action content keeps the 4 pt gap
    /// used by the SwiftUI reply label and sits where the bar's column puts it.
    override func layoutSubviews() {
      super.layoutSubviews()
      let alignment = contentStyle == .reading ? .leading : contentAlignment
      let gap: CGFloat = currentImage != nil && currentTitle != nil ? 4 : 0
      let imageWidth = currentImage != nil ? imageView?.frame.width ?? 0 : 0
      let titleWidth = currentTitle != nil ? titleLabel?.frame.width ?? 0 : 0
      let contentWidth = imageWidth + gap + titleWidth
      let start: CGFloat =
        switch alignment {
        case .leading: horizontalPadding
        case .center: (bounds.width - contentWidth) / 2
        case .trailing: bounds.width - horizontalPadding - contentWidth
        }
      if currentImage != nil, let imageView {
        imageView.frame.origin.x = start
        if currentTitle != nil { titleLabel?.frame.origin.x = imageView.frame.maxX + gap }
        if badgeView.image != nil {
          // The mark overlaps the symbol's top trailing corner and stays inside the bounds.
          let size = badgeView.bounds.size
          badgeView.frame.origin = CGPoint(
            x: min(bounds.width - size.width, imageView.frame.maxX - size.width * 0.55),
            y: max(0, imageView.frame.minY - size.height * 0.35))
        }
      } else if currentTitle != nil {
        titleLabel?.frame.origin.x = start
      }
    }
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
      bounds.contains(point)
    }
    @objc private func prepareFeedback() {
      if pressFeedback { haptic.prepare() }
    }
    @objc private func press() {
      pressedAt = .now
      if pressFeedback, !showsMenuAsPrimaryAction { haptic.play() }
      onPress?()
    }
  }
#endif
