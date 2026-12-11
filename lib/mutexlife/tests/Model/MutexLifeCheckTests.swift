// SPDX-License-Identifier: BSD-3-Clause

import ModelCheck
import MutexLife
import Testing

/// Three threads take one mutex once each (lib/mutexlife/MutexLife.swift, the
/// file the kernel compiles), through the fast path and then the slow one.
/// Each operation on the word or the holder is its own step; the scheduler
/// lock is a word of its own, waited for on doorbell 0, so the fast paths
/// run between the steps of a slow one as they do on other CPUs. A blocked
/// thread waits on its own doorbell (2 + its number); doorbell 1 rings when
/// the word is freed (the kernel's waiter for a holder spins on that, or on
/// the holder appearing, which here is written in the step that took the
/// lock). Each doorbell's count is also kept in memory, read without a step
/// (a waiter that read it before a ring sees the ring at once). Thread 0
/// holds the lock from the start. Checked: never two holders; a waiter
/// lends to a thread that holds the lock or is letting it go (the holder it
/// found, between clearing the holder and its wakeup); and every thread
/// gets the lock.
enum OneMutex: MutexWorld {
    typealias Lock = Int
    typealias Thread = Int

    // Words: the lock word, holder + 1, the scheduler lock, the queue (three
    // slots and a count), how many hold it, each thread letting it go (1
    // from clearing the holder to its wakeup), and the doorbells' counts.
    static let word = 0, holderWord = 1, sched = 2, queue = 3, queued = 6, inside = 7, releasing = 8, rings = 11
    static let words = 16
    static let threads = 3
    nonisolated(unsafe) static var mem: UnsafeMutablePointer<Int>! = nil
    nonisolated(unsafe) static var broken = false

    static var retakesWithOne: Bool { broken }

    static func get(_ at: Int) -> Int {
        Checker.observe(UInt64(bitPattern: Int64(mem[at])))
        return mem[at]
    }

    static func exchange(_: Int, _ value: UInt32) -> UInt32 {
        Checker.step("exchange(\(value))")
        let old = get(word)
        mem[word] = Int(value)
        if value == 0 { ring(1) }  // freed: a waiter for the holder looks again
        return UInt32(old)
    }

    static func ring(_ bell: Int) {
        Checker.kernelAdd(bell)
        mem[rings + bell] += 1  // after: a waiter that read the old count wakes at once
    }

    static func rang(_ bell: Int) -> Int64 { Int64(mem[rings + bell]) }

    static func holder(_: Int) -> Int? {
        // Read in the exchange's step (the kernel reads it next, under the scheduler lock).
        let value = get(holderWord)
        return value == 0 ? nil : value - 1
    }

    // No step of its own: the holder is written in the step that took or
    // lets go of the lock.
    static func setHolder(_: Int, _ thread: Int?) {
        if thread == nil { mem[releasing + mem[holderWord] - 1] = 1 }
        mem[holderWord] = thread.map { $0 + 1 } ?? 0
    }

    static func holderMark(_: Int) -> Int64 { rang(1) }
    static func awaitHolder(_: Int, after mark: Int64) { Checker.kernelWaitAbove(1, mark) }

    static func takeScheduler() {
        while true {
            let seen = rang(0)
            if get(sched) == 0 {
                mem[sched] = 1
                return
            }
            Checker.kernelWaitAbove(0, seen)
        }
    }

    static func dropScheduler() {
        mem[sched] = 0
        ring(0)
    }

    static func scheduled<R>(_ body: () -> R) -> R {
        takeScheduler()
        let result = body()
        dropScheduler()
        return result
    }

    static func block(_: Int, _ me: Int, lendingTo owner: Int) {
        let seen = rang(2 + me)
        let count = get(queued)
        mem[queue + count] = me
        mem[queued] = count + 1
        Checker.expect(get(holderWord) == owner + 1 || get(releasing + owner) == 1,
                       "a waiter lent to a thread that neither holds the lock nor is letting it go")
        dropScheduler()
        Checker.kernelWaitAbove(2 + me, seen)
        takeScheduler()
    }

    static func own(_: Int, _: Int) {}

    static func wake(_: Int, _ me: Int) {
        let count = get(queued)
        guard count > 0 else { return }
        let first = mem[queue]
        for i in 1..<count { mem[queue + i - 1] = mem[queue + i] }
        mem[queued] = count - 1
        ring(2 + first)
    }

    /// Thread 0 holds the lock from the start (`reset`) and lets it go;
    /// the others take it.
    static func run(_ me: Int) {
        if me != 0, !MutexLife<OneMutex>.tryLock(0, me) { MutexLife<OneMutex>.lockSlow(0, me) }
        if me == 0 { Checker.step("holding") }
        mem[inside] += 1
        Checker.expect(get(inside) == 1, "two threads hold the lock")
        Checker.step("critical section")
        mem[inside] -= 1
        if MutexLife<OneMutex>.unlockFast(0) { MutexLife<OneMutex>.wakeOne(0, me) }
        mem[releasing + me] = 0
    }
}

@Suite(.serialized) struct MutexModels {
    static func check(broken: Bool, threads: Int = OneMutex.threads) -> Checker.Result {
        OneMutex.broken = broken
        let region = UnsafeMutableRawBufferPointer.allocate(byteCount: OneMutex.words * 8, alignment: 8)
        defer { region.deallocate() }
        OneMutex.mem = region.baseAddress!.assumingMemoryBound(to: Int.self)
        let model = Checker.Model(
            name: "the kernel mutex", regions: [region], counters: 2 + OneMutex.threads,
            reset: {
                for i in 0..<OneMutex.words { OneMutex.mem[i] = 0 }
                OneMutex.mem[OneMutex.word] = 1  // thread 0's
                OneMutex.mem[OneMutex.holderWord] = 1
            },
            threads: (0..<threads).map { me in { OneMutex.run(me) } },
            final: { done, _ in
                done.allSatisfy { $0 } ? nil : "a thread never got the lock (a lost wakeup)"
            })
        return Checker.check(model)
    }

    @Test func everyThreadGetsItAlone() {
        let result = Self.check(broken: false)
        #expect(result.ok, "\(result.failure ?? "")")
    }

    @Test func aWokenWaiterRetakingWithOneLosesTheOthers() {
        let failure = Self.check(broken: true).failure ?? ""
        #expect(failure.contains("never got the lock"), "retaking with exchange(1): no lost wakeup found \(failure)")
    }
}
