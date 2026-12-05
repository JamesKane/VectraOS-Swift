// SPDX-License-Identifier: BSD-3-Clause

import CKernel
import Fmt
import Synchronization

/// Cross-CPU boot self-test: per-CPU identity, and a counter incremented
/// under one SpinLock by every CPU at once.
///
/// The increment is a deliberately non-atomic load + store (relaxed
/// atomics, so the compiler can't fold the loop): it only adds up if the
/// lock provides mutual exclusion. CPUs wait at `go` so they all contend
/// together.
enum SmpSelfTest {
    static var identity: UInt32 { 1 }
    static var contended: UInt32 { 2 }
    static var iterations: Int { 100_000 }

    static let lock = SpinLock()
    static let counter = Atomic<Int>(0)
    static let go = Atomic<Bool>(false)

    static func contend() {
        while !go.load(ordering: .acquiring) {
            arch_spin_pause()
        }
        for _ in 0..<iterations {
            lock.withLock {
                counter.store(counter.load(ordering: .relaxed) + 1, ordering: .relaxed)
            }
        }
    }

    /// Releases every CPU into the test, runs the boot CPU's share, then
    /// checks every online CPU's results. A mechanism, not a timing: each
    /// CPU gets 10 s to finish (12 cores at firmware's slowest operating
    /// point, the CIX Sky1's, took longer than a spin count allowed).
    static func run() -> Bool {
        go.store(true, ordering: .releasing)
        contend()
        var online = 0
        let giveUp = Clock.now() + 10_000_000_000
        for i in 1..<Smp.count {
            let record = unsafe UnsafePointer<PerCpu>(bitPattern: UInt(Smp.records[i]))!
            guard unsafe record.pointee.online.load(ordering: .acquiring) else { continue }
            online += 1
            var results: UInt32 = 0
            while Clock.now() < giveUp {
                results = unsafe record.pointee.checkedIn.load(ordering: .acquiring)
                if results & contended != 0 { break }
                arch_spin_pause()
            }
            guard results == identity | contended else {
                report(cpu: i, results: results, hardwareId: unsafe record.pointee.hardwareId)
                return false
            }
        }
        let total = lock.withLock { counter.load(ordering: .relaxed) }
        guard total == (online + 1) * iterations else {
            panicConsole?.write("smp: ")
            panicConsole?.write(decimal: UInt64(total))
            panicConsole?.write(" increments of ")
            panicConsole?.write(decimal: UInt64((online + 1) * iterations))
            panicConsole?.write("\n")
            return false
        }
        return true
    }

    /// Which CPU failed and how. A CPU stores both bits when it finishes:
    /// none is one that hadn't; no identity bit, one that came up as
    /// someone else.
    private static func report(cpu: Int, results: UInt32, hardwareId: UInt64) {
        guard let console = panicConsole else { return }
        console.write("smp: cpu ")
        console.write(decimal: UInt64(cpu))
        console.write(" (")
        console.write(hex: hardwareId)
        console.write(results == 0 ? ") hadn't finished in 10 s" : ") came up as another CPU")
        console.write("; ")
        console.write(decimal: UInt64(counter.load(ordering: .relaxed)))
        console.write(" increments so far\n")
    }
}
