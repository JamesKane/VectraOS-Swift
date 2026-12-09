// SPDX-License-Identifier: BSD-3-Clause

// A packet source: the one packet of a persistent binding or a kernel
// event, generic over a world (D166's pattern; Swift, with no imports). The
// kernel compiles this file into its own module (kernel/CMakeLists.txt) over
// its ports (Object/Port.swift), and PacketLifeCheckTests runs the same file
// on the model checker.
//
// The source owns its packet, so firing never allocates. An event writes the
// payload, counts itself and queues the packet if it isn't queued. Taking
// the packet off the queue starts a new count. The port's packets lock
// guards all of it, so an event is in the packet a reader copies or in the
// one queued next, never in neither.

/// What the logic touches.
public protocol PacketWorld {
    associatedtype Source

    /// The lock of the source's port.
    static func withPacketsLock<R>(_ source: Source, _ body: () -> R) -> R

    // The source and its packet (packets lock).
    static func queued(_ source: Source) -> Bool
    static func setQueued(_ source: Source, _ queued: Bool)
    static func countEvent(_ source: Source)
    static func zeroCount(_ source: Source)
    /// Appends the packet to the port's queue.
    static func link(_ source: Source)
    /// Takes it out of the queue, unread; false if it isn't there.
    static func unlink(_ source: Source) -> Bool

    /// Frees the source, its packet, and its hold on the port. No lock held.
    static func free(_ source: Source)

    // The logic broken on purpose, as it was, for the checker to catch. The
    // kernel's world has the defaults, and none of what only this needs.
    /// A lock of the source's own guards the count, and a reader hands the
    /// packet back after taking it.
    static var takesInSteps: Bool { get }
    static func withSourceLock<R>(_ source: Source, _ body: () -> R) -> R
    static func retired(_ source: Source) -> Bool
    static func setRetired(_ source: Source)
}

public extension PacketWorld {
    static var takesInSteps: Bool { false }
    static func withSourceLock<R>(_ source: Source, _ body: () -> R) -> R { body() }
    static func retired(_ source: Source) -> Bool { false }
    static func setRetired(_ source: Source) {}
}

public enum PacketLife<W: PacketWorld> {
    /// An event: `payload` writes what it says. True if this queued the
    /// packet, and the caller wakes a reader.
    public static func fire(_ source: W.Source, _ payload: () -> Void) -> Bool {
        if W.takesInSteps {
            let queue = W.withSourceLock(source) { () -> Bool in
                payload()
                return count(source)
            }
            if queue { W.withPacketsLock(source) { W.link(source) } }
            return queue
        }
        return W.withPacketsLock(source) { () -> Bool in
            payload()
            guard count(source) else { return false }
            W.link(source)
            return true
        }
    }

    /// Counts the event; true if the packet must be queued.
    private static func count(_ source: W.Source) -> Bool {
        W.countEvent(source)
        if W.queued(source) { return false }
        W.setQueued(source, true)
        return true
    }

    /// The packet has been copied off the queue (or dropped from it): the
    /// next event queues it again, from count 0. Packets lock held.
    public static func taken(_ source: W.Source) {
        if W.takesInSteps { return }
        W.setQueued(source, false)
        W.zeroCount(source)
    }

    /// What a reader did after taking the packet, the broken way: nothing
    /// now.
    public static func handedBack(_ source: W.Source) {
        guard W.takesInSteps else { return }
        let gone = W.withSourceLock(source) { () -> Bool in
            W.setQueued(source, false)
            W.zeroCount(source)
            return W.retired(source)
        }
        if gone { W.free(source) }
    }

    /// The owner reports no more: a packet still queued goes with it. Not
    /// concurrently with `fire`.
    public static func retire(_ source: W.Source) {
        if W.takesInSteps {
            let now = W.withSourceLock(source) { () -> Bool in
                W.setRetired(source)
                if W.queued(source), W.withPacketsLock(source, { W.unlink(source) }) {
                    W.setQueued(source, false)
                }
                return !W.queued(source)  // a reader has it: it goes when handed back
            }
            if now { W.free(source) }
            return
        }
        W.withPacketsLock(source) {
            if W.queued(source) {
                _ = W.unlink(source)
                W.setQueued(source, false)
            }
        }
        W.free(source)
    }
}
