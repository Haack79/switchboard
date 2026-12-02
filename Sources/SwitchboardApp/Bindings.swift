import SwiftUI

extension Binding {
  /// True while the set holds `element`. Setting it to true inserts `element`. Setting it to false removes it.
  func contains<E: Hashable>(_ element: E) -> Binding<Bool> where Value == Set<E> {
    Binding<Bool>(
      get: { wrappedValue.contains(element) },
      set: { if $0 { wrappedValue.insert(element) } else { wrappedValue.remove(element) } })
  }
}

extension Binding<Bool> {
  /// True while `optional` holds a value. Setting it to false sets `optional` to nil, as dismissing a dialog does.
  init<T>(isPresent optional: Binding<T?>) {
    self.init(get: { optional.wrappedValue != nil }, set: { if !$0 { optional.wrappedValue = nil } })
  }
}

extension BoardModel {
  /// True while `key` holds a value. Dismissing the sheet or dialog sets `key` to nil.
  func isPresent<T>(_ key: ReferenceWritableKeyPath<BoardModel, T?>) -> Binding<Bool> {
    Binding(get: { self[keyPath: key] != nil }, set: { if !$0 { self[keyPath: key] = nil } })
  }
}
