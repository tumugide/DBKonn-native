import SwiftUI

/// `@State`, spelled so it builds with the Command Line Tools.
///
/// In the macOS 27 SDK, the attribute `@State` resolves to a SwiftUI *macro*
/// whose compiler plugin ships only with Xcode, so `swift build` under the
/// CLT fails with "plugin for module 'SwiftUIMacros' not found". Holding a
/// `State` as a plain stored property sidesteps the macro: SwiftUI discovers
/// nested `DynamicProperty` storage the same way, so the behaviour is
/// identical under both toolchains.
@propertyWrapper
struct ViewState<Value>: DynamicProperty {
    private var storage: State<Value>

    init(wrappedValue: Value) {
        storage = State(initialValue: wrappedValue)
    }

    var wrappedValue: Value {
        get { storage.wrappedValue }
        nonmutating set { storage.wrappedValue = newValue }
    }

    var projectedValue: Binding<Value> { storage.projectedValue }
}
