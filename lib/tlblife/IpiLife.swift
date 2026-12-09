// SPDX-License-Identifier: BSD-3-Clause

// One cross-CPU call at a time through a shared mailbox, generic over a
// world as TlbLife.swift is; the kernel's is Irq/Ipi.swift. The caller
// counts its targets, posts to them, and waits until each has run the
// function. The targets are chosen once: a CPU that becomes ready during
// the call is left to the next, so no CPU is posted without being counted.

public protocol IpiWorld {
    static var cpuCount: Int { get }
    static var current: Int { get }
    static func isReady(_ cpu: Int) -> Bool
    /// Takes the mailbox, serving calls made to this CPU while waiting.
    static func claim()
    static func unclaim()
    static func post(_ cpu: Int)
    /// Serving calls made to this CPU while waiting.
    static func waitForAnswers()

    // The logic broken on purpose, as it was, for the checker to catch.
    static var scansTwice: Bool { get }
}

public extension IpiWorld {
    static var scansTwice: Bool { false }
}

public enum IpiLife<W: IpiWorld> {
    /// Runs a function on the ready CPUs of `cpus` but this one; how many
    /// ran it. `publish` writes the function and how many will answer.
    public static func call(cpus: UInt64, publish: (_ targets: Int) -> Void) -> Int {
        W.claim()
        let targets = chosen(cpus)
        let count = targets.nonzeroBitCount
        if count > 0 {
            publish(count)
            let posted = W.scansTwice ? chosen(cpus) : targets
            for cpu in 0..<W.cpuCount where posted & (1 << UInt64(cpu)) != 0 { W.post(cpu) }
            W.waitForAnswers()
        }
        W.unclaim()
        return count
    }

    private static func chosen(_ cpus: UInt64) -> UInt64 {
        var targets: UInt64 = 0
        for cpu in 0..<W.cpuCount where cpu != W.current && cpus & (1 << UInt64(cpu)) != 0 && W.isReady(cpu) {
            targets |= 1 << UInt64(cpu)
        }
        return targets
    }
}
