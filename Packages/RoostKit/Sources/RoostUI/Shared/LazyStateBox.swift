/// Types that can be allocated lazily inside a `@State`-owned `LazyStateBox`.
@MainActor protocol LazyStateInitializable: AnyObject {
  init()
}

/// Defers allocating a `@State`-owned reference model until the surviving SwiftUI view instance
/// first accesses it. Repeated view value initializations never allocate the wrapped model.
@MainActor final class LazyStateBox<Value: LazyStateInitializable> {
  private var storage: Value?

  init() {}

  var value: Value {
    if let storage { return storage }
    let created = Value()
    storage = created
    return created
  }

  var existing: Value? { storage }
}
