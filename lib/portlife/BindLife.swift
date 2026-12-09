// SPDX-License-Identifier: BSD-3-Clause

// A binding made through a handle, generic over a world. Swift, with no
// imports: the kernel compiles this file into its own module
// (kernel/CMakeLists.txt) over its observers (Object/Wait.swift), and the
// host's PortLife target compiles the same file for BindLifeCheckTests
// (D166's pattern).
//
// A binding ends when its handle does: closing the handle empties its slot,
// then cancels the bindings made through it. Making one looks the handle up
// first, so a close can run between the lookup and the registration and
// find nothing to cancel. The maker therefore looks again afterwards.

/// What the logic touches.
public protocol BindWorld {
    /// An object, and the handle (of a table) a binding to it is made
    /// through.
    associatedtype Binding

    /// The handle still names the object. (Under the table's lock.)
    static func named(_ binding: Binding) -> Bool
    /// Drops the bindings made through the handle, as its close does. (Under
    /// the object's lock.)
    static func cancel(_ binding: Binding)

    // The logic broken on purpose, as it was, for the checker to catch.
    /// The maker registers and doesn't look again.
    static var bindsBlind: Bool { get }
}

public extension BindWorld {
    static var bindsBlind: Bool { false }
}

public enum BindLife<W: BindWorld> {
    /// Runs `register`, which adds the binding (or fires it at once). A
    /// handle that has gone by then takes the binding with it: the maker
    /// still succeeds, as if the close had come just after. The maker keeps
    /// a reference to the object until this returns.
    public static func bind<E: Error>(_ binding: W.Binding, _ register: () throws(E) -> Void) throws(E) {
        try register()
        if !W.bindsBlind && !W.named(binding) { W.cancel(binding) }
    }
}
