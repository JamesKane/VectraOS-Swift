// SPDX-License-Identifier: BSD-3-Clause

// A channel pair's queues, its READABLE signal, replies to calls and the
// closing of an end, generic over a world (D166's pattern; Swift, with no
// imports). The kernel compiles this file into its own module
// (kernel/CMakeLists.txt) over its endpoints (Object/Channel.swift), and
// ChannelLifeCheckTests runs the same file on the model checker.
//
// The pair's lock guards both queues and the pending calls. Signals change
// under an end's own lock, taken after the pair's lock is dropped, so a
// signal can arrive late: a write's READABLE may be set after the read that
// took its message. Two rules keep a binding on READABLE (which fires when
// it rises) from waiting for good:
// - a read that empties the queue clears READABLE, then sets it again if a
//   write refilled the queue meanwhile;
// - a read that finds the queue empty clears a READABLE still set.
//
// An end closes once (`close`): at its last handle (the kernel's
// lastHandleClosed), or as its record goes if no handle closed it. The pair
// is unlinked under the lock, so a write either way after it is refused, and
// each waiting call ends there: one made through the closing end with
// CANCELED, one waiting for the closing end's reply with PEER_CLOSED. Its
// unread messages stay until its record goes.

/// What the logic touches.
public protocol ChannelWorld {
    associatedtype End
    associatedtype Message
    associatedtype Call

    static func withPairLock<R>(_ end: End, _ body: () -> R) -> R

    // Pair lock held.
    /// The other end, nil once either has closed.
    static func peer(_ end: End) -> End?
    static func unlinkPeer(_ end: End)
    static func first(_ end: End) -> Message?
    /// Queues `message` for `end`'s reader; how many it now has.
    static func append(_ end: End, _ message: Message) -> Int
    static func removeFirst(_ end: End)
    /// A call made through `end`, still waiting, that `message` answers.
    static func pendingCall(_ end: End, answeredBy message: Message) -> Call?
    /// Gives the call its reply and keeps the call for the caller of `write`.
    static func reply(_ call: Call, _ message: Message)
    static func isPending(_ call: Call) -> Bool
    static func abandon(_ call: Call)
    /// Takes the call off `end`'s list.
    static func forget(_ end: End, _ call: Call)
    /// Marks `end` closed; false if it already was.
    static func markClosed(_ end: End) -> Bool
    /// A call made through `end` still waiting, if there is one.
    static func anyPendingCall(_ end: End) -> Call?
    /// Ends a waiting call without a reply (`how`), and keeps it for the
    /// closer past the pair's lock.
    static func end(_ call: Call, _ how: CallEnd)

    /// Wakes the call's caller and drops the closer's hold on it. No lock
    /// held.
    static func finish(_ call: Call)
    /// The other end is gone: PEER_CLOSED, not WRITABLE (its own lock).
    static func showPeerClosed(_ end: End)

    /// Keeps `end` alive past the pair's lock; false if it is going.
    static func tryRetain(_ end: End) -> Bool
    static func release(_ end: End)

    // Signals (the end's own lock, taken within).
    static func readableShows(_ end: End) -> Bool
    static func showReadable(_ end: End, _ readable: Bool)

    // The logic broken on purpose, as it was or could be, for the checker to
    // catch. The kernel's world has the defaults.
    /// A read that empties the queue doesn't look again after clearing.
    static var clearsForGood: Bool { get }
    /// A read that finds the queue empty leaves READABLE as it is.
    static var leavesStale: Bool { get }
}

public extension ChannelWorld {
    static var clearsForGood: Bool { false }
    static var leavesStale: Bool { false }
}

/// How a call ends without a reply when an end closes.
public enum CallEnd {
    /// The end it waits on closed (its server's): PEER_CLOSED.
    case peerClosed
    /// The end it was made through lost its last handle: CANCELED.
    case canceled
}

/// What became of a written message.
public enum Written<Call> {
    /// The other end is gone: the writer still has the message.
    case refused
    /// A pending call took it; the writer wakes the caller.
    case replied(Call)
    /// Queued, the reader now having `depth`.
    case queued(depth: Int)
}

public enum Read<Message> {
    case peerClosed, shouldWait
    /// The next message isn't one the reader accepts; it stays.
    case refused
    case message(Message)
}

public enum ChannelLife<W: ChannelWorld> {
    /// `message` from `end` to its peer: to the pending call it answers (if
    /// `matchingCalls`), else into the queue.
    public static func write(_ end: W.End, _ message: W.Message, matchingCalls: Bool) -> Written<W.Call> {
        var readable: W.End? = nil
        let written = W.withPairLock(end) { () -> Written<W.Call> in
            guard let other = W.peer(end) else { return .refused }
            if matchingCalls, let call = W.pendingCall(other, answeredBy: message) {
                W.reply(call, message)
                return .replied(call)
            }
            let first = W.first(other) == nil
            let depth = W.append(other, message)
            if first && W.tryRetain(other) { readable = other }
            return .queued(depth: depth)
        }
        if let readable {
            W.showReadable(readable, true)
            W.release(readable)
        }
        return written
    }

    /// Takes `end`'s next message, if `accept` has it.
    public static func read(_ end: W.End, _ accept: (W.Message) -> Bool) -> Read<W.Message> {
        var emptied = false
        let read = W.withPairLock(end) { () -> Read<W.Message> in
            guard let message = W.first(end) else { return W.peer(end) == nil ? .peerClosed : .shouldWait }
            guard accept(message) else { return .refused }
            W.removeFirst(end)
            emptied = W.first(end) == nil
            return .message(message)
        }
        if case .shouldWait = read { foundEmpty(end) }
        if emptied { clearReadable(end) }
        return read
    }

    /// A read (or a look) found the queue empty with the peer there: a
    /// READABLE still set is stale. Left set, the next write's set would be
    /// no rise.
    public static func foundEmpty(_ end: W.End) {
        if !W.leavesStale && W.readableShows(end) { clearReadable(end) }
    }

    private static func clearReadable(_ end: W.End) {
        W.showReadable(end, false)
        if W.clearsForGood { return }
        if W.withPairLock(end, { W.first(end) != nil }) { W.showReadable(end, true) }
    }

    /// Closes `end` (its last handle gone, or its last reference): the
    /// pair is unlinked, so writes either way are refused; the peer shows
    /// PEER_CLOSED; calls waiting on the peer for `end` to answer end with
    /// PEER_CLOSED, and calls made through `end` with CANCELED. Its unread
    /// messages stay until its record goes. Once; later closes do nothing.
    public static func close(_ end: W.End) {
        var other: W.End? = nil
        let first = W.withPairLock(end) { () -> Bool in
            guard W.markClosed(end) else { return false }
            if let peer = W.peer(end) {
                W.unlinkPeer(peer)
                if W.tryRetain(peer) { other = peer }
            }
            W.unlinkPeer(end)
            return true
        }
        guard first else { return }
        if let other { W.showPeerClosed(other) }
        // The calls, one at a time: each is kept (retained) past the lock
        // and woken outside it. No call is listed after its end closed but
        // one that fails at once (its write is refused).
        while let call = W.withPairLock(end, { () -> W.Call? in
            if let call = W.anyPendingCall(end) {
                W.end(call, .canceled)
                return call
            }
            if let other, let call = W.anyPendingCall(other) {
                W.end(call, .peerClosed)
                return call
            }
            return nil
        }) {
            W.finish(call)
        }
        if let other { W.release(other) }
    }

    /// The caller has stopped waiting: the call is off the list, and no
    /// reply can reach it after this. True if one had already.
    public static func endCall(_ end: W.End, _ call: W.Call, replied: (W.Call) -> Bool) -> Bool {
        W.withPairLock(end) { () -> Bool in
            W.forget(end, call)
            if W.isPending(call) { W.abandon(call) }
            return replied(call)
        }
    }
}
