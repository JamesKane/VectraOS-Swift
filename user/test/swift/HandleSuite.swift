import CroiRuntime
import Synchronization

/// What a handle value looks like and when one stops naming its object:
/// part of the interface programs see, pinned before the table is
/// rewritten (lib/handletable). Bits 31:10 are the slot plus one, 9:2 its
/// generation, 1:0 set. Run with the objects suite, with no other thread of
/// this process making handles meanwhile.
enum HandleChecks {
    static func run() {
        layout()
        reuse()
        badValues()
        replacedOnce()
        movedOnce()
    }

    /// process_start moves its handle before it looks at the process's
    /// state, so starting a thread in this (running) process moves one and
    /// then says BAD_STATE. Two at once move it once.
    static func movedOnce() {
        var thread: UInt32 = 0
        let name: StaticString = "never"
        check(unsafe Sys.call(CROI_SYS_THREAD_CREATE, UInt64(td_runtime_process_self),
                              UInt64(UInt(bitPattern: name.utf8Start)), 5, 0, Sys.address(&thread)), is: 0,
              "a thread never started")
        let unstarted = Handle(adopting: thread)
        unstartedThread = unstarted.raw
        // Each round leaves the moved handle behind, to the process's end.
        race(5_000, "a handle is moved once", left: 5_000) { value in
            Sys.call(CROI_SYS_PROCESS_START, UInt64(td_runtime_process_self), UInt64(unstartedThread), 0x1000, 0,
                     UInt64(value), 0) == Status.badState
        }
    }

    /// Two calls that use up one handle at the same time: one gets it. `use`
    /// is what each thread does, giving back whether it did; the object ends
    /// with `left` handles more than it began with.
    static func race(_ rounds: Int, _ what: StaticString, left: Int = 0,
                     _ use: @convention(c) (UInt32) -> Bool) {
        let counter = Handle(creating: CROI_SYS_COUNTER_CREATE)
        raceUse = use
        raceRound.store(0, ordering: .releasing)
        raceDone.store(0, ordering: .releasing)
        let helper = Thread(racer, UInt64(rounds))
        var twice = 0
        for round in 1...rounds {
            var value: UInt32 = 0
            check(Sys.duplicate(counter.arg, UInt64(CROI_RIGHT_TRANSFER), &value), is: 0, "a handle to race for")
            raceValue = value
            raceRound.store(round, ordering: .releasing)
            let mine = use(value)
            while raceDone.load(ordering: .acquiring) != round {}
            if mine && raceWon { twice += 1 }
        }
        helper.join()
        check(twice == 0, what)
        var count = croi_info_handle_count_t()
        check(Sys.call(CROI_SYS_OBJECT_GET_INFO, counter.arg, UInt64(CROI_INFO_HANDLE_COUNT), Sys.address(&count),
                       UInt64(MemoryLayout<croi_info_handle_count_t>.size)), is: 0, "its handle count")
        check(Int(count.handle_count) == 1 + left, what)
    }

    /// A handle without the duplicate right is not copied by replacing it.
    static func replacedOnce() {
        race(20_000, "a handle is replaced once") { value in
            var out: UInt32 = 0
            guard Sys.duplicate(UInt64(value), UInt64(CROI_RIGHT_SAME_RIGHTS), &out,
                                UInt64(CROI_HANDLE_DUPLICATE_CONSUME)) == 0 else { return false }
            _ = croi_handle_close(out)
            return true
        }
    }

    static func slot(_ value: UInt32) -> UInt32 { value >> 10 }
    static func generation(_ value: UInt32) -> UInt32 { (value >> 2) & 0xFF }

    static func new() -> UInt32 {
        var out: UInt32 = 0
        check(Sys.call(CROI_SYS_COUNTER_CREATE, 0, Sys.address(&out)), is: 0, "a handle")
        return out
    }

    /// object_get_info(HANDLE_BASIC), which makes no handle.
    static func status(_ value: UInt32) -> Int64 {
        var info = croi_info_handle_basic_t()
        return Sys.call(CROI_SYS_OBJECT_GET_INFO, UInt64(value), UInt64(CROI_INFO_HANDLE_BASIC), Sys.address(&info),
                        UInt64(MemoryLayout<croi_info_handle_basic_t>.size))
    }

    static func layout() {
        let first = new(), second = new()
        check(first & 3 == 3 && second & 3 == 3, "the low bits are set")
        check(slot(first) != 0 && slot(second) != 0 && slot(first) != slot(second), "each names a slot of its own")
        _ = croi_handle_close(first)
        _ = croi_handle_close(second)
    }

    /// The lowest free slot is taken again, a generation on; after 256 the
    /// first value names a handle once more.
    static func reuse() {
        let low = new(), high = new()
        check(slot(low) < slot(high), "slots in order")
        _ = croi_handle_close(low)
        _ = croi_handle_close(high)
        let again = new()
        check(slot(again) == slot(low), "the lowest free slot first")
        check(generation(again) == (generation(low) + 1) & 0xFF, "a generation on")
        check(status(low), is: Status.badHandle, "the closed value, its slot reused")
        var value = again
        for _ in 0..<255 {
            _ = croi_handle_close(value)
            value = new()
        }
        check(value == low, "256 on, the same value")
        check(status(low), is: 0, "which names a handle again")
        _ = croi_handle_close(value)
    }

    static func badValues() {
        let value = new()
        check(status(0), is: Status.badHandle, "no handle")
        for bits: UInt32 in 0...2 {
            check(status(value & ~3 | bits), is: Status.badHandle, "low bits not set")
        }
        check(status(3), is: Status.badHandle, "no slot")
        check(status(0xFFFF_FC03), is: Status.badHandle, "a slot past the table")
        check(status(value ^ 1 << 2), is: Status.badHandle, "another generation")
        check(Int64(croi_handle_close(0)), is: 0, "closing no handle")
        _ = croi_handle_close(value)
    }
}

private nonisolated(unsafe) var raceUse: (@convention(c) (UInt32) -> Bool)? = nil
private nonisolated(unsafe) var raceValue: UInt32 = 0
private nonisolated(unsafe) var raceWon = false
private let raceRound = Atomic<Int>(0)
private let raceDone = Atomic<Int>(0)

private func racer(_ rounds: UInt64) {
    for round in 1...Int(rounds) {
        while raceRound.load(ordering: .acquiring) != round {}
        raceWon = raceUse!(raceValue)
        raceDone.store(round, ordering: .releasing)
    }
    Thread.exit()
}

private nonisolated(unsafe) var unstartedThread: UInt32 = 0
