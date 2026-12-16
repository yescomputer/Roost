#if canImport(UIKit)
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import UIKit

  /// Builds a native `UIMenu` directly from `PostMenuBuilder.build(context:)` so native cells and
  /// SwiftUI `TimelinePostMenuContent` share one menu definition with zero duplicated conditions.
  @MainActor enum PostMenuUIKitBuilder {
    private static var symbolCache: [String: UIImage] = [:]

    static func symbolImage(_ name: String?) -> UIImage? {
      guard let name else { return nil }
      if let cached = symbolCache[name] { return cached }
      guard let image = UIImage(systemName: name) else { return nil }
      if symbolCache.count > 64 { symbolCache.removeAll(keepingCapacity: true) }
      symbolCache[name] = image
      return image
    }

    static func makeMenu(
      nodes: [PostMenuNode],
      perform: @escaping @MainActor (PostMenuAction) -> Void
    ) -> UIMenu {
      UIMenu(title: "", children: buildElements(from: nodes, perform: perform))
    }

    /// Wraps menu construction in an uncached `UIDeferredMenuElement` so scrolling cells perform
    /// zero menu allocations and tapping `···` always builds fresh live state.
    static func makeDeferredMenu(
      provider:
        @escaping @MainActor () -> (
          nodes: [PostMenuNode],
          onOpen: (() -> Void)?,
          perform: @MainActor (PostMenuAction) -> Void
        )
    ) -> UIMenu {
      let deferred = UIDeferredMenuElement.uncached { completion in
        let resolved = provider()
        resolved.onOpen?()
        completion(buildElements(from: resolved.nodes, perform: resolved.perform))
      }
      return UIMenu(title: "", children: [deferred])
    }

    private static func buildElements(
      from nodes: [PostMenuNode],
      perform: @escaping @MainActor (PostMenuAction) -> Void
    ) -> [UIMenuElement] {
      // Split flat siblings by `.divider` into `.displayInline` groups so UIKit renders the exact
      // same visual dividers as SwiftUI `Divider()`.
      var groups: [[UIMenuElement]] = [[]]
      for node in nodes {
        switch node {
        case .divider:
          if !groups[groups.count - 1].isEmpty {
            groups.append([])
          }
        case .compactPalette(let items):
          let paletteActions = items.map { makeAction($0, perform: perform) }
          let paletteMenu = UIMenu(
            title: "",
            options: [.displayInline, .displayAsPalette],
            children: paletteActions)
          if !groups[groups.count - 1].isEmpty {
            groups.append([])
          }
          groups[groups.count - 1].append(paletteMenu)
          groups.append([])
        case .section(let title, let children):
          let sectionMenu = UIMenu(
            title: title,
            options: .displayInline,
            children: buildElements(from: children, perform: perform))
          if !groups[groups.count - 1].isEmpty {
            groups.append([])
          }
          groups[groups.count - 1].append(sectionMenu)
          groups.append([])
        case .submenu(let title, let image, let identifier, let disabled, let children):
          let submenu = UIMenu(
            title: title,
            image: symbolImage(image),
            children: buildElements(from: children, perform: perform))
          submenu.accessibilityIdentifier = identifier
          if disabled {
            // UIMenu itself cannot be disabled; show a disabled action placeholder matching SwiftUI.
            let disabledAction = UIAction(
              title: title, image: symbolImage(image), attributes: .disabled
            ) { _ in }
            disabledAction.accessibilityIdentifier = identifier
            groups[groups.count - 1].append(disabledAction)
          } else {
            groups[groups.count - 1].append(submenu)
          }
        case .infoText(let title, let identifier):
          let info = UIAction(title: title, attributes: .disabled) { _ in }
          info.accessibilityIdentifier = identifier
          groups[groups.count - 1].append(info)
        case .item(let item):
          groups[groups.count - 1].append(makeAction(item, perform: perform))
        }
      }

      let nonEmpty = groups.filter { !$0.isEmpty }
      guard nonEmpty.count > 1 else { return nonEmpty.first ?? [] }
      return nonEmpty.map { group in
        if group.count == 1, let menu = group[0] as? UIMenu, menu.options.contains(.displayInline) {
          return menu
        }
        return UIMenu(title: "", options: .displayInline, children: group)
      }
    }

    private static func makeAction(
      _ item: PostMenuItem,
      perform: @escaping @MainActor (PostMenuAction) -> Void
    ) -> UIAction {
      var attributes: UIMenuElement.Attributes = []
      if item.destructive { attributes.insert(.destructive) }
      if item.disabled { attributes.insert(.disabled) }
      let action = UIAction(
        title: item.title,
        image: symbolImage(item.systemImage),
        attributes: attributes
      ) { _ in
        perform(item.action)
      }
      action.accessibilityIdentifier = item.identifier
      return action
    }
  }
#endif
