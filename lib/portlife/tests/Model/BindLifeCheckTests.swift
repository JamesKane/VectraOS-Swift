// SPDX-License-Identifier: BSD-3-Clause

import ModelCheck
import PortLife
import Testing

/// A binding racing the close of its handle (lib/portlife/BindLife.swift,
/// the file the kernel compiles). One object, one or two handles to it.
enum BindModel: BindWorld {
    typealias Binding = Void

    // Words: the first handle is open, references to the object, bindings on
    // it, the object is gone.
    static let open = 0, refs = 1, bindings = 2, gone = 3, words = 4
    nonisolated(unsafe) static var mem: UnsafeMutablePointer<Int64>! = nil
    nonisolated(unsafe) static var broken = false
    static var bindsBlind: Bool { broken }

    static func get(_ at: Int) -> Int64 {
        let value = mem[at]
        Checker.observe(UInt64(bitPattern: value))
        return value
    }

    static func named(_: Void) -> Bool {
        Checker.step("the table")
        return get(open) != 0
    }

    static func cancel(_: Void) {
        Checker.step("cancel")
        mem[bindings] = 0
    }

    static func release() {
        Checker.step("release")
        mem[refs] = get(refs) - 1
        if mem[refs] == 0 {
            Checker.expect(get(bindings) == 0, "destroyed with waits registered")
            mem[gone] = 1
        }
    }

    /// object_bind: look the handle up, register, drop the reference.
    static func binder() {
        Checker.step("look up")
        guard get(open) != 0 else { return }  // BAD_HANDLE
        mem[refs] += 1
        BindLife<BindModel>.bind(()) {
            Checker.step("register")
            Checker.expect(get(gone) == 0, "bound to an object that is gone")
            mem[bindings] += 1
        }
        release()
    }

    /// handle_close: empty the slot, cancel, drop the slot's reference.
    static func closer() {
        Checker.step("empty the slot")
        mem[open] = 0
        cancel(())
        release()
    }
}

/// The checker keeps one run's state in globals: the port models take turns.
@Suite(.serialized)
struct PortModels {}

extension PortModels {
    struct BindLifeCheckTests {
        typealias M = BindModel

        /// `others`: handles to the object besides the one bound through.
        static func check(others: Int, asItWas: Bool) -> Checker.Result {
            M.broken = asItWas
            let region = UnsafeMutableRawBufferPointer.allocate(byteCount: M.words * 8, alignment: 8)
            defer { region.deallocate() }
            M.mem = region.baseAddress!.assumingMemoryBound(to: Int64.self)
            let model = Checker.Model(
                name: "bind and close, \(others) other handles", regions: [region], counters: 1,
                reset: {
                    M.mem[M.open] = 1
                    M.mem[M.refs] = Int64(1 + others)
                },
                threads: [{ M.binder() }, { M.closer() }],
                final: { done, _ in
                    if done.contains(false) { return "an actor didn't finish" }
                    if M.mem[M.bindings] != 0 { return "a binding outlived its handle" }
                    if M.mem[M.refs] != Int64(others) { return "\(M.mem[M.refs]) references left" }
                    return nil
                })
            return Checker.check(model)
        }

        @Test func noBindingOutlivesItsHandle() {
            for others in [0, 1] {
                let result = Self.check(others: others, asItWas: false)
                #expect(result.ok, "\(result.failure ?? "")")
            }
        }

        /// Without the second look, one did: with other handles it stayed on the
        /// object, and with none the object was destroyed under it (a kernel
        /// panic).
        @Test func registeringBlindLeftOne() {
            let orphan = Self.check(others: 1, asItWas: true)
            #expect(orphan.failure?.contains("outlived its handle") == true, "\(orphan.failure ?? "nothing found")")
            let last = Self.check(others: 0, asItWas: true)
            #expect(last.failure?.contains("waits registered") == true, "\(last.failure ?? "nothing found")")
        }
    }
}
