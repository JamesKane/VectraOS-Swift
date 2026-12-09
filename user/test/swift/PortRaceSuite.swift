// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime
import Synchronization

/// Ports with two threads at once: a binding made while its handle closes,
/// and a doorbell rung while it is being read.
enum PortRaces {
    static func run() {
        boundWhileClosing()
        lastHandleClosedWhileBinding()
        rungWhileRead()
    }

    static var once: UInt32 { UInt32(CROI_BIND_SIGNALS) }
    static var positive: UInt64 { UInt64(CROI_COUNTER_POSITIVE) }

    /// Closing the handle a binding is made through ends it, however the
    /// two calls fall: nothing is delivered for it afterwards.
    static func boundWhileClosing() {
        let port = Port()
        let helper = closing(4_000)
        var strays = 0
        for round in 1...4_000 {
            let counter = Handle(creating: CROI_SYS_COUNTER_CREATE)
            var through: UInt32 = 0
            check(Sys.duplicate(counter.arg, UInt64(CROI_RIGHT_SAME_RIGHTS), &through), is: 0, "a second handle")
            let bound = bindAgainstClose(port, through, round)
            check(bound == 0 || bound == Status.badHandle, "bound, or too late")
            check(croi_counter_add(counter.raw, 1) == 0, "counter_add")
            if !port.empty { strays += 1 }
        }
        helper.join()
        check(strays == 0, "no binding outlives its handle")
    }

    /// The same with the object's only handle: the binding must not be left
    /// on an object that is going.
    static func lastHandleClosedWhileBinding() {
        let port = Port()
        let helper = closing(4_000)
        for round in 1...4_000 {
            var only: UInt32 = 0
            check(Sys.call(CROI_SYS_COUNTER_CREATE, 0, Sys.address(&only)), is: 0, "a counter")
            let bound = bindAgainstClose(port, only, round)
            check(bound == 0 || bound == Status.badHandle, "bound, or too late")
        }
        helper.join()
        check(port.empty, "nothing fired")
    }

    /// A thread that closes `toClose` at each round.
    private static func closing(_ rounds: UInt64) -> Thread {
        portRound.store(0, ordering: .releasing)
        portDone.store(0, ordering: .releasing)
        return Thread(closer, rounds)
    }

    private static func bindAgainstClose(_ port: borrowing Port, _ handle: UInt32, _ round: Int) -> Int64 {
        var items = InlineArray<1, croi_bind_item_t>(repeating: croi_bind_item_t(
            handle: handle, options: once, key: 1, trigger: positive, status: 1, reserved: 0))
        toClose = handle
        portRound.store(round, ordering: .releasing)
        stagger(round)
        let done = port.bind(&items)
        while portDone.load(ordering: .acquiring) != round {}
        return done < 0 ? done : Int64(items[0].status)
    }

    /// A CHANGE packet counts the adds since the last was read. One made
    /// while a packet is being read is in that packet or in another.
    static func rungWhileRead() {
        let port = Port()
        let rounds = 20_000
        portRound.store(0, ordering: .releasing)
        portDone.store(0, ordering: .releasing)
        let counter = Handle(creating: CROI_SYS_COUNTER_CREATE)
        check(port.bind(counter, UInt32(CROI_BIND_CHANGE) | UInt32(CROI_BIND_PERSISTENT), key: 2) == 0, "a doorbell")
        toRing = counter.raw
        let helper = Thread(ringer, UInt64(rounds))
        var lost = 0
        var value: UInt64 = 0
        for round in 1...rounds {
            check(croi_counter_add(counter.raw, 1) == 0, "counter_add")
            portRound.store(round, ordering: .releasing)
            stagger(round)
            let wanted = value + 2
            var seen: UInt64 = 0
            var packets = 0
            while seen < wanted {
                guard let packet = port.next(deadline: Sys.now() + 100_000_000) else { break }
                seen = packet.payload.1
                packets += Int(packet.payload.2)
            }
            while portDone.load(ordering: .acquiring) != round {}
            if seen < wanted { lost += 1 }
            value = wanted
            if lost > 0 { break }  // each costs a deadline
        }
        portRound.store(-1, ordering: .releasing)
        helper.join()
        check(lost == 0, "no add goes unreported")
    }

    /// A few spins, different each round, so the two calls meet at
    /// different points.
    static func stagger(_ round: Int) {
        for _ in 0..<(round % 97) { portSpin.wrappingAdd(1, ordering: .relaxed) }
    }
}

private nonisolated(unsafe) var toClose: UInt32 = 0
private nonisolated(unsafe) var toRing: UInt32 = 0
private let portRound = Atomic<Int>(0)
private let portDone = Atomic<Int>(0)
private let portSpin = Atomic<Int>(0)

private func closer(_ rounds: UInt64) {
    for round in 1...Int(rounds) {
        while portRound.load(ordering: .acquiring) != round {}
        _ = croi_handle_close(toClose)
        portDone.store(round, ordering: .releasing)
    }
    Thread.exit()
}

private func ringer(_ rounds: UInt64) {
    for round in 1...Int(rounds) {
        var now = portRound.load(ordering: .acquiring)
        while now != round && now != -1 { now = portRound.load(ordering: .acquiring) }
        if now == -1 { break }
        _ = croi_counter_add(toRing, 1)
        portDone.store(round, ordering: .releasing)
    }
    Thread.exit()
}
