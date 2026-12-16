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

  private struct AlwaysEditingModifier<Trigger: Equatable>: ViewModifier {
    let active: Bool
    let refreshTrigger: Trigger
    @State private var editMode: EditMode
    @State private var refreshGeneration = 0

    init(active: Bool, refreshTrigger: Trigger) {
      self.active = active
      self.refreshTrigger = refreshTrigger
      _editMode = State(initialValue: active ? .active : .inactive)
    }

    func body(content: Content) -> some View {
      content
        .environment(\.editMode, $editMode)
        .onChange(of: active) { _, next in
          editMode = next ? .active : .inactive
        }
        .onChange(of: refreshTrigger) {
          guard active else { return }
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

  /// Same as `alwaysEditing(_:)`, refreshing edit controls without animation whenever
  /// `refreshTrigger` changes (for dynamic lists where rows can be inserted while active).
  func alwaysEditing<Trigger: Equatable>(_ active: Bool, refreshTrigger: Trigger) -> some View {
    #if os(iOS)
      modifier(AlwaysEditingModifier(active: active, refreshTrigger: refreshTrigger))
    #else
      self
    #endif
  }
}
