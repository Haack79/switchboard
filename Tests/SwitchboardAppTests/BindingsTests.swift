import SwiftUI
import Testing

@testable import SwitchboardApp

@MainActor
@Suite struct BindingsTests {
  @MainActor
  private final class Box<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
    var binding: Binding<Value> { Binding(get: { self.value }, set: { self.value = $0 }) }
  }

  @Test func containsReadsInsertsAndRemovesTheElement() {
    let box = Box<Set<String>>(["a"])
    #expect(box.binding.contains("a").wrappedValue)
    #expect(!box.binding.contains("b").wrappedValue)
    box.binding.contains("b").wrappedValue = true
    #expect(box.value == ["a", "b"])
    box.binding.contains("a").wrappedValue = false
    #expect(box.value == ["b"])
  }

  @Test func isPresentClearsTheValueOnFalseAndKeepsItOnTrue() {
    let box = Box<Int?>(1)
    let presented = Binding(isPresent: box.binding)
    #expect(presented.wrappedValue)
    presented.wrappedValue = true
    #expect(box.value == 1)
    presented.wrappedValue = false
    #expect(box.value == nil)
    #expect(!presented.wrappedValue)
  }
}
