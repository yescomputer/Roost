import Observation

/// Per-key observation for a model's keyed state. The model keeps its whole dictionary or set
/// unobserved and reports each change here; a view that reads one key through `value(for:)` is
/// redrawn only when that key changes, not for every other post's or user's state.
@MainActor final class KeyedObservation<Key: Hashable, Value: Equatable> {
  @MainActor @Observable final class Slot {
    var value: Value?
    init(_ value: Value?) { self.value = value }
  }
  /// One slot per key a view asked about.
  private var slots: [Key: Slot] = [:]

  /// The value for `key`, observed for that key only. `current` is the model's value, read
  /// when the key has no slot yet.
  func value(for key: Key, current: @autoclosure () -> Value?) -> Value? {
    if let slot = slots[key] { return slot.value }
    let slot = Slot(current())
    slots[key] = slot
    return slot.value
  }

  /// Hands one key's new value to the views reading it.
  func publish(_ key: Key, _ value: Value?) {
    guard let slot = slots[key], slot.value != value else { return }
    slot.value = value
  }

  /// Hands every key that differs between `old` and `new` to the views reading it.
  func publish(from old: [Key: Value], to new: [Key: Value]) {
    guard !slots.isEmpty else { return }
    for key in Set(old.keys).union(new.keys) where old[key] != new[key] {
      publish(key, new[key])
    }
  }
}

extension KeyedObservation where Value == Bool {
  /// Membership of `key` in a set the model keeps, observed for that key only.
  func contains(_ key: Key, current: @autoclosure () -> Bool) -> Bool {
    value(for: key, current: current()) ?? false
  }

  /// Hands every key whose membership differs between `old` and `new` to the views reading it.
  func publish(from old: Set<Key>, to new: Set<Key>) {
    guard !slots.isEmpty else { return }
    for key in old.symmetricDifference(new) { publish(key, new.contains(key)) }
  }
}
