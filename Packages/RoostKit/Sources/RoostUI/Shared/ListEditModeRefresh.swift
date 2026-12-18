import SwiftUI

#if os(iOS)
  /// Refreshes SwiftUI `List` / `Form` editing accessories without animation so cells inserted
  /// while `editMode` is already `.active` receive their remove and reorder controls on iOS 27.
  @MainActor
  enum ListEditModeRefresh {
    static func cycle(
      _ setEditMode: (EditMode) -> Void,
      shouldRestore: () -> Bool
    ) async {
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) { setEditMode(.inactive) }
      try? await Task.sleep(for: .milliseconds(20))
      guard !Task.isCancelled, shouldRestore() else { return }
      withTransaction(transaction) { setEditMode(.active) }
    }
  }

  private struct AlwaysEditingModifier<Row: Hashable>: ViewModifier {
    let active: Bool
    let rows: [Row]
    @State private var editMode: EditMode
    @State private var refreshGeneration = 0

    init(active: Bool, rows: [Row]) {
      self.active = active
      self.rows = rows
      _editMode = State(initialValue: active ? .active : .inactive)
    }

    func body(content: Content) -> some View {
      content
        .environment(\.editMode, $editMode)
        .onChange(of: active) { _, next in
          editMode = next ? .active : .inactive
        }
        // Only a row that arrived lacks its controls: removing or reordering rows refreshes
        // nothing, so the controls of the rows that stay do not blink.
        .onChange(of: rows) { previous, current in
          guard active, !Set(current).isSubset(of: previous) else { return }
          refreshGeneration &+= 1
        }
        .task(id: refreshGeneration) {
          guard refreshGeneration > 0, active else { return }
          await ListEditModeRefresh.cycle(
            { editMode = $0 },
            shouldRestore: { active }
          )
        }
    }
  }
#endif

extension View {
  /// A reorderable list that is always in edit mode while it can be changed, so it needs no
  /// Edit button; read-only, it shows no handles.
  func alwaysEditing(_ active: Bool) -> some View {
    #if os(iOS)
      environment(\.editMode, .constant(active ? .active : .inactive))
    #else
      self
    #endif
  }

  /// Same as `alwaysEditing(_:)` for a list whose `rows` can be inserted while it is active:
  /// edit controls are refreshed without animation when a row arrives.
  func alwaysEditing<Row: Hashable>(_ active: Bool, rows: [Row]) -> some View {
    #if os(iOS)
      modifier(AlwaysEditingModifier(active: active, rows: rows))
    #else
      self
    #endif
  }
}
