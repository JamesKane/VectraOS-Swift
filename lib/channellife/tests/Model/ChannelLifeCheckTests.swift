// SPDX-License-Identifier: BSD-3-Clause

import ChannelLife
import ModelCheck
import Testing

/// One direction of a channel pair, with a binding on the reading end's
/// READABLE, and a call made through that end
/// (lib/channellife/ChannelLife.swift, the file the kernel compiles). End 0
/// writes to end 1; a message is its number. Either end may close.
enum ChannelModel: ChannelWorld {
    typealias End = Int
    typealias Message = Int
    typealias Call = Int

    // Words: messages queued for end 1 (a ring of 4: head, tail, slots),
    // READABLE, its rises, the rises seen when the reader last found the
    // queue empty, messages read, the call (0 pending, 1 replied, 2
    // abandoned, 3 ended PEER_CLOSED, 4 CANCELED), its reply, whether it is
    // listed (on end 1, waiting for end 0), whether the pair is linked, the
    // ends closed (a bit each), the ends showing PEER_CLOSED (a bit each),
    // the calls a closer woke, the writes refused.
    static let head = 0, tail = 1, slots = 2, readable = 6, rises = 7, slept = 8, got = 9, call = 10, replyAt = 11,
               listed = 12, linked = 13, closed = 14, peerShown = 15, finished = 16, refused = 17, words = 18
    nonisolated(unsafe) static var mem: UnsafeMutablePointer<Int64>! = nil
    nonisolated(unsafe) static var broken = (clears: false, stale: false)
    static var clearsForGood: Bool { broken.clears }
    static var leavesStale: Bool { broken.stale }

    static func get(_ at: Int) -> Int64 {
        let value = mem[at]
        Checker.observe(UInt64(bitPattern: value))
        return value
    }

    static func withPairLock<R>(_: Int, _ body: () -> R) -> R {
        Checker.step("pair lock")
        return body()
    }
    static func peer(_ end: Int) -> Int? { get(linked) != 0 ? 1 - end : nil }
    static func unlinkPeer(_: Int) { mem[linked] = 0 }
    static func first(_: Int) -> Int? {
        get(head) == get(tail) ? nil : Int(get(slots + Int(get(head))))
    }
    static func append(_: Int, _ message: Int) -> Int {
        mem[slots + Int(get(tail))] = Int64(message)
        mem[tail] += 1
        return Int(mem[tail] - mem[head])
    }
    static func removeFirst(_: Int) { mem[head] += 1 }
    static func pendingCall(_: Int, answeredBy message: Int) -> Int? {
        get(listed) != 0 && get(call) == 0 ? 1 : nil
    }
    static func reply(_: Int, _ message: Int) {
        mem[call] = 1
        mem[replyAt] = Int64(message)
    }
    static func isPending(_: Int) -> Bool { get(call) == 0 }
    static func abandon(_: Int) { mem[call] = 2 }
    static func forget(_: Int, _: Int) { mem[listed] = 0 }
    static func markClosed(_ end: Int) -> Bool {
        guard get(closed) & (1 << end) == 0 else { return false }
        mem[closed] |= 1 << end
        return true
    }
    static func anyPendingCall(_ end: Int) -> Int? {
        end == 1 && get(listed) != 0 && get(call) == 0 ? 1 : nil
    }
    static func end(_: Int, _ how: CallEnd) {
        Checker.expect(mem[listed] != 0, "a call ended after its caller left")
        mem[call] = how == .canceled ? 4 : 3
    }
    static func finish(_: Int) {
        Checker.step("wake the caller")
        mem[finished] += 1
    }
    static func showPeerClosed(_ end: Int) {
        Checker.step("PEER_CLOSED")
        mem[peerShown] |= 1 << end
    }
    static func tryRetain(_: Int) -> Bool { true }
    static func release(_: Int) {}
    static func readableShows(_: Int) -> Bool {
        Checker.step("signals")
        return get(readable) != 0
    }
    static func showReadable(_: Int, _ on: Bool) {
        Checker.step(on ? "READABLE" : "not READABLE")
        if on && mem[readable] == 0 { mem[rises] += 1 }
        mem[readable] = on ? 1 : 0
    }

    static func write(_ message: Int, matchingCalls: Bool = false) {
        if case .refused = ChannelLife<ChannelModel>.write(0, message, matchingCalls: matchingCalls) {
            mem[refused] += 1
        }
    }

    /// A read; finding nothing, the reader goes to sleep on the binding,
    /// having consumed the rises there were.
    static func read() {
        Checker.step("read")
        let before = mem[rises]
        switch ChannelLife<ChannelModel>.read(1, { _ in true }) {
        case .message: mem[got] += 1
        case .shouldWait: mem[slept] = before
        case .peerClosed:
            Checker.expect(mem[head] == mem[tail], "PEER_CLOSED with a message still queued")
        default: Checker.expect(false, "neither a message nor SHOULD_WAIT")
        }
    }
}

@Suite(.serialized)
struct ChannelLifeCheckTests {
    typealias M = ChannelModel

    static func check(_ threads: [() -> Void], clears: Bool = false, stale: Bool = false,
                      calling: Bool = false, final: @escaping () -> String?) -> Checker.Result {
        M.broken = (clears, stale)
        let region = UnsafeMutableRawBufferPointer.allocate(byteCount: M.words * 8, alignment: 8)
        defer { region.deallocate() }
        M.mem = region.baseAddress!.assumingMemoryBound(to: Int64.self)
        let model = Checker.Model(
            name: "a channel", regions: [region], counters: 1,
            reset: {
                M.mem[M.slept] = -1  // not asleep
                M.mem[M.linked] = 1
                if calling { M.mem[M.listed] = 1 }
            },
            threads: threads,
            final: { done, _ in done.contains(false) ? "an actor didn't finish" : final() })
        return Checker.check(model)
    }

    /// A reader whose last empty read is behind every rise is not woken
    /// again: then there must be nothing to read, and READABLE clear so the
    /// next write rises.
    static func notStranded() -> String? {
        let asleep = M.mem[M.slept] >= 0 && M.mem[M.rises] == M.mem[M.slept]
        guard asleep else { return nil }
        if M.mem[M.head] != M.mem[M.tail] { return "a message waits for a reader nothing will wake" }
        if M.mem[M.readable] != 0 { return "READABLE left set: the next write is no rise" }
        return nil
    }

    static var writerAndReader: [() -> Void] {
        [{ M.write(1); M.write(2) }, { M.read(); M.read(); M.read() }]
    }

    @Test func theReaderIsAlwaysWoken() {
        let result = Self.check(Self.writerAndReader, final: Self.notStranded)
        #expect(result.ok, "\(result.failure ?? "")")
    }

    @Test func eachRuleIsNeeded() {
        let cleared = Self.check(Self.writerAndReader, clears: true, final: Self.notStranded)
        #expect(cleared.failure != nil, "clearing without a second look: nothing found")
        let stale = Self.check(Self.writerAndReader, stale: true, final: Self.notStranded)
        #expect(stale.failure != nil, "leaving a stale READABLE: nothing found")
    }

    /// A reply racing the caller giving up: the caller has it, or it is in
    /// the caller's queue, never both or neither.
    @Test func aReplyHasOnePlace() {
        let result = Self.check([
            { _ = ChannelLife<ChannelModel>.write(0, 7, matchingCalls: true) },
            {
                if ChannelLife<ChannelModel>.endCall(1, 1, replied: { _ in M.get(M.call) == 1 }) { M.mem[M.got] += 1 }
            },
        ], calling: true) {
            let queued = M.mem[M.tail] - M.mem[M.head]
            return M.mem[M.got] + queued == 1 ? nil : "\(M.mem[M.got]) taken, \(queued) queued"
        }
        #expect(result.ok, "\(result.failure ?? "")")
    }

    /// The writer closes after its writes, racing the reader: every message
    /// written is read or still queued (never PEER_CLOSED ahead of one),
    /// and the reader's end shows PEER_CLOSED, so a reader that slept on
    /// READABLE or PEER_CLOSED is woken.
    @Test func aCloseLosesNoMessage() {
        let result = Self.check([
            { M.write(1); M.write(2); ChannelLife<ChannelModel>.close(0) },
            { M.read(); M.read(); M.read() },
        ]) {
            let queued = M.mem[M.tail] - M.mem[M.head]
            if M.mem[M.got] + queued != 2 { return "\(M.mem[M.got]) read, \(queued) queued of 2" }
            return M.mem[M.peerShown] & 2 != 0 ? nil : "the reader's end doesn't show PEER_CLOSED"
        }
        #expect(result.ok, "\(result.failure ?? "")")
    }

    /// The reader's end closes while the writer writes: a write after the
    /// close is refused (the writer keeps its message), one before it is
    /// queued; the writer's end shows PEER_CLOSED.
    @Test func aWriteAfterTheCloseIsRefused() {
        let result = Self.check([
            { M.write(1); M.write(2) },
            { ChannelLife<ChannelModel>.close(1) },
        ]) {
            let queued = M.mem[M.tail] - M.mem[M.head]
            if queued + M.mem[M.refused] != 2 { return "\(queued) queued, \(M.mem[M.refused]) refused of 2" }
            if M.mem[M.linked] != 0 { return "the pair still linked" }
            return M.mem[M.peerShown] & 1 != 0 ? nil : "the writer's end doesn't show PEER_CLOSED"
        }
        #expect(result.ok, "\(result.failure ?? "")")
    }

    /// The end a call was made through closes as its reply comes: the
    /// caller has the reply, or the call ends CANCELED and is woken once;
    /// a reply refused stays with its writer.
    @Test func aCallIsRepliedOrCanceled() {
        let result = Self.check([
            { M.write(7, matchingCalls: true) },
            { ChannelLife<ChannelModel>.close(1) },
        ], calling: true) {
            switch (M.mem[M.call], M.mem[M.finished]) {
            case (1, 0): return M.mem[M.refused] == 0 ? nil : "replied and refused"
            case (4, 1): return M.mem[M.refused] == 1 ? nil : "canceled, its reply not refused"
            case let (state, woken): return "call state \(state), woken \(woken) times"
            }
        }
        #expect(result.ok, "\(result.failure ?? "")")
    }

    /// The caller gives up as the end it waits on closes: the close ends
    /// only a call still listed, once.
    @Test func aCloseEndsOnlyAListedCall() {
        let result = Self.check([
            { ChannelLife<ChannelModel>.close(0) },
            { _ = ChannelLife<ChannelModel>.endCall(1, 1, replied: { _ in M.get(M.call) == 1 }) },
        ], calling: true) {
            switch (M.mem[M.call], M.mem[M.finished]) {
            case (2, 0), (3, 1): return nil  // abandoned by its caller, or ended by the close
            case let (state, woken): return "call state \(state), woken \(woken) times"
            }
        }
        #expect(result.ok, "\(result.failure ?? "")")
    }

    /// Both ends close at once: the call ends once, CANCELED or
    /// PEER_CLOSED, whichever close takes it.
    @Test func twoClosesEndACallOnce() {
        let result = Self.check([
            { ChannelLife<ChannelModel>.close(0) },
            { ChannelLife<ChannelModel>.close(1) },
        ], calling: true) {
            let state = M.mem[M.call]
            return (state == 3 || state == 4) && M.mem[M.finished] == 1
                ? nil : "call state \(state), woken \(M.mem[M.finished]) times"
        }
        #expect(result.ok, "\(result.failure ?? "")")
    }
}
