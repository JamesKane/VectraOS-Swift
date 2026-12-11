// SPDX-License-Identifier: BSD-3-Clause

// The kernel Mutex's protocol (D221), generic over a world as TlbLife.swift
// is. The kernel compiles this file into its own module
// (kernel/CMakeLists.txt) over its threads and scheduler
// (Sched/Thread.swift), and MutexLifeCheckTests runs the same file on the
// model checker.
//
// One word, changed only by exchange (an AMO, never an LR/SC loop): 0 free,
// 1 held, 2 held and maybe waited for. Taking it is exchange(1); a lock that
// wasn't free is then exchange(2) under the scheduler lock, which either
// takes it (the word was 0) or queues the caller, lending to the holder, in
// the same step. Unlocking is exchange(0), and only a 2 takes the scheduler
// lock, to wake the first waiter, which takes the lock again as any caller
// does (another may take it first).
//
// The rules:
// - a waiter woken takes the lock with exchange(2), never exchange(1): the
//   waiters still queued need the next unlock to wake one;
// - an exchange(1) that found 2 has hidden the waiters, so it is followed
//   by exchange(2) at once, which takes the lock or marks it again;
// - the holder is published before anything that could make a waiter wait
//   for it, and cleared before the word is: a waiter that finds the lock
//   held with no holder waits for one to appear (an interrupts-masked
//   window on the taking CPU) rather than block lending to no one.

public protocol MutexWorld {
    associatedtype Lock
    associatedtype Thread: Equatable

    /// The lock word's exchange: acquire and release.
    static func exchange(_ lock: Lock, _ value: UInt32) -> UInt32
    static func holder(_ lock: Lock) -> Thread?
    /// Publishes or clears the holder (and whatever the world keeps with
    /// it: the kernel's aspace lock pins its holder to its CPU).
    static func setHolder(_ lock: Lock, _ thread: Thread?)
    /// A mark read before the slow path looks for the holder, for
    /// `awaitHolder`.
    static func holderMark(_ lock: Lock) -> Int64
    /// Waits until the lock is free or its holder is published (since `mark`).
    static func awaitHolder(_ lock: Lock, after mark: Int64)
    /// Runs `body` under the scheduler lock.
    static func scheduled<R>(_ body: () -> R) -> R
    /// Under the scheduler lock: queues `me` on the lock, lending to
    /// `owner`, and blocks until woken; returns with the lock held again.
    static func block(_ lock: Lock, _ me: Thread, lendingTo owner: Thread)
    /// Under the scheduler lock: `me` took the lock with waiters queued;
    /// they lend to it.
    static func own(_ lock: Lock, _ me: Thread)
    /// Under the scheduler lock: `me` let the lock go; it stops being lent
    /// to, and the first waiter is woken.
    static func wake(_ lock: Lock, _ me: Thread)

    // The logic broken on purpose, for the checker to catch.
    static var retakesWithOne: Bool { get }
}

public extension MutexWorld {
    static var retakesWithOne: Bool { false }
}

public enum MutexLife<W: MutexWorld> {
    /// One attempt: true if the lock is `me`'s now. Never blocks, and never
    /// leaves waiters hidden.
    public static func tryLock(_ lock: W.Lock, _ me: W.Thread) -> Bool {
        switch W.exchange(lock, 1) {
        case 0:
            W.setHolder(lock, me)
            return true
        case 2:
            // Waiters were marked: mark them again, which takes the lock if
            // it was freed meanwhile.
            guard W.exchange(lock, 2) == 0 else { return false }
            W.setHolder(lock, me)
            return true
        default:
            return false
        }
    }

    /// The rest of `lock` after a `tryLock` that failed: returns holding it.
    public static func lockSlow(_ lock: W.Lock, _ me: W.Thread) {
        var woken = false
        while true {
            let mark = W.holderMark(lock)
            let took: Bool? = W.scheduled {
                if W.exchange(lock, woken && W.retakesWithOne ? 1 : 2) == 0 {
                    W.setHolder(lock, me)
                    W.own(lock, me)
                    return true
                }
                guard let owner = W.holder(lock) else { return nil }  // being taken or let go
                W.block(lock, me, lendingTo: owner)
                return false
            }
            switch took {
            case .some(true): return
            case .some(false): woken = true
            case .none: W.awaitHolder(lock, after: mark)
            }
        }
    }

    /// Lets `lock` go: true if a waiter may be queued (call `wakeOne`).
    public static func unlockFast(_ lock: W.Lock) -> Bool {
        W.setHolder(lock, nil)
        return W.exchange(lock, 0) == 2
    }

    /// After an `unlockFast` that returned true.
    public static func wakeOne(_ lock: W.Lock, _ me: W.Thread) {
        W.scheduled { W.wake(lock, me) }
    }
}
