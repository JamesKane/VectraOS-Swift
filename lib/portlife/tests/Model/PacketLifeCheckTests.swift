// SPDX-License-Identifier: BSD-3-Clause

import ModelCheck
import PortLife
import Testing

/// A packet source with events on one side and a reader on the other
/// (lib/portlife/PacketLife.swift, the file the kernel compiles).
enum PacketModel: PacketWorld {
    typealias Source = Void

    // Words: the queued mark, the packet is on the queue, its count, its
    // value, events fired, events a reader was told of, the last value read,
    // freed, retired.
    static let marked = 0, linked = 1, counted = 2, value = 3, fired = 4, told = 5, seen = 6, freed = 7, gone = 8
    static let words = 9
    nonisolated(unsafe) static var mem: UnsafeMutablePointer<Int64>! = nil
    nonisolated(unsafe) static var locked = false
    nonisolated(unsafe) static var broken = false
    static var takesInSteps: Bool { broken }

    static func get(_ at: Int) -> Int64 {
        if at != told && at != seen && at != fired { Checker.expect(mem[freed] == 0, "a source used after it was freed") }
        let v = mem[at]
        Checker.observe(UInt64(bitPattern: v))
        return v
    }

    static func withPacketsLock<R>(_: Void, _ body: () -> R) -> R {
        Checker.step("packets lock")
        locked = true
        defer { locked = false }
        return body()
    }
    static func withSourceLock<R>(_: Void, _ body: () -> R) -> R {
        Checker.step("source lock")
        return body()
    }
    static func queued(_: Void) -> Bool { get(marked) != 0 }
    static func setQueued(_: Void, _ queued: Bool) { mem[marked] = queued ? 1 : 0 }
    static func countEvent(_: Void) { mem[counted] = get(counted) + 1 }
    static func zeroCount(_: Void) { mem[counted] = 0 }
    static func link(_: Void) {
        Checker.expect(get(linked) == 0, "queued twice")
        mem[linked] = 1
    }
    static func unlink(_: Void) -> Bool {
        defer { mem[linked] = 0 }
        return get(linked) != 0
    }
    static func free(_: Void) {
        Checker.step("free")
        Checker.expect(mem[freed] == 0, "freed twice")
        Checker.expect(mem[linked] == 0, "freed while queued")
        mem[freed] = 1
    }
    static func retired(_: Void) -> Bool { get(gone) != 0 }
    static func setRetired(_: Void) { mem[gone] = 1 }

    static func event() {
        _ = PacketLife<PacketModel>.fire(()) {
            mem[fired] += 1
            mem[value] = mem[fired]
        }
    }

    /// port_wait: copy the packet off the queue, if one is there.
    static func read() {
        let had = withPacketsLock(()) { () -> Bool in
            guard mem[linked] != 0 else { return false }
            Checker.observe(UInt64(mem[counted] << 8 | mem[value]))
            mem[told] += mem[counted]
            mem[seen] = mem[value]
            mem[linked] = 0
            PacketLife<PacketModel>.taken(())
            return true
        }
        if had {
            Checker.step("hand back")
            PacketLife<PacketModel>.handedBack(())
        }
    }
}

extension PortModels {
    struct PacketLifeCheckTests {
        typealias M = PacketModel

        static func check(_ threads: [() -> Void], asItWas: Bool, final: @escaping () -> String?) -> Checker.Result {
            M.broken = asItWas
            let region = UnsafeMutableRawBufferPointer.allocate(byteCount: M.words * 8, alignment: 8)
            defer { region.deallocate() }
            M.mem = region.baseAddress!.assumingMemoryBound(to: Int64.self)
            let model = Checker.Model(
                name: "a packet source", regions: [region], counters: 1, reset: { M.locked = false },
                threads: threads,
                final: { done, _ in done.contains(false) ? "an actor didn't finish" : final() })
            return Checker.check(model)
        }

        /// What a reader was told, or finds queued, covers every event.
        static func allReported() -> String? {
            let left = M.mem[M.linked] != 0 ? M.mem[M.counted] : 0
            if M.mem[M.told] + left != M.mem[M.fired] {
                return "\(M.mem[M.fired]) events, \(M.mem[M.told]) read and \(left) queued"
            }
            if M.mem[M.linked] == 0 && M.mem[M.seen] != M.mem[M.fired] { return "the last value was never read" }
            return nil
        }

        static var twoAndTwo: [() -> Void] {
            [{ M.event(); M.event() }, { M.read(); M.read() }]
        }

        @Test func everyEventIsReported() {
            let result = Self.check(Self.twoAndTwo, asItWas: false, final: Self.allReported)
            #expect(result.ok, "\(result.failure ?? "")")
        }

        /// Taken and handed back in two steps, an event between them was counted
        /// into a packet already copied, then zeroed.
        @Test func handingBackLostOne() {
            let result = Self.check(Self.twoAndTwo, asItWas: true, final: Self.allReported)
            #expect(result.failure?.contains("events,") == true || result.failure?.contains("never read") == true,
                    "\(result.failure ?? "nothing found")")
        }

        @Test func retiredWhileRead() {
            let result = Self.check([{ M.event(); PacketLife<PacketModel>.retire(()) }, { M.read() }], asItWas: false) {
                M.mem[M.freed] == 1 ? nil : "never freed"
            }
            #expect(result.ok, "\(result.failure ?? "")")
        }
    }
}
