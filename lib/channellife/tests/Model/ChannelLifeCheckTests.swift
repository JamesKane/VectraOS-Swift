// SPDX-License-Identifier: BSD-3-Clause

import ChannelLife
import ModelCheck
import Testing

/// One direction of a channel pair, with a binding on the reading end's
/// READABLE, and a call made through that end
/// (lib/channellife/ChannelLife.swift, the file the kernel compiles). End 0
/// writes to end 1; a message is its number.
enum ChannelModel: ChannelWorld {
    typealias End = Int
    typealias Message = Int
    typealias Call = Int

    // Words: messages queued for end 1 (a ring of 4: head, tail, slots),
    // READABLE, its rises, the rises seen when the reader last found the
    // queue empty, messages read, the call (0 pending, 1 replied, 2
    // abandoned), its reply, whether it is listed.
    static let head = 0, tail = 1, slots = 2, readable = 6, rises = 7, slept = 8, got = 9, call = 10, replyAt = 11,
               listed = 12, words = 13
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
    static func peer(_ end: Int) -> Int? { 1 - end }
    static func unlinkPeer(_: Int) {}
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

    static func write(_ message: Int) {
        _ = ChannelLife<ChannelModel>.write(0, message, matchingCalls: false)
    }

    /// A read; finding nothing, the reader goes to sleep on the binding,
    /// having consumed the rises there were.
    static func read() {
        Checker.step("read")
        let before = mem[rises]
        switch ChannelLife<ChannelModel>.read(1, { _ in true }) {
        case .message: mem[got] += 1
        case .shouldWait: mem[slept] = before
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
}
