// SPDX-License-Identifier: BSD-3-Clause

import HandleLife
import ModelCheck
import Testing

/// Handle tables on the model checker (D166's pattern): the kernel's logic
/// (lib/handletable/HandleLife.swift, the same file) over two tables and an
/// object in one checked region. A lock's body is one step; what happens
/// outside one is a step each. Threads race to use up one handle, and what
/// must hold is judged when they are done.
enum HandleModel: HandleWorld {
    typealias Table = Int
    typealias Object = Int
    typealias Kind = Int
    /// Process 1, whose table is table 1.
    typealias Process = Int

    static let transferRight: UInt32 = 1, duplicate: UInt32 = 2, same: UInt32 = 4, other: UInt32 = 8
    static var maxHandles: Int { 3 }
    static var generationMask: UInt32 { 3 }
    static var sameRights: UInt32 { same }
    static var duplicateRight: UInt32 { duplicate }

    // Per table: slots used, first free, count, then (object, rights,
    // generation) for each slot. Then the object, then each actor's result.
    static let tableSize = 16, objectAt = 32, refs = 0, handleCount = 1, held = 2, unhandled = 3, resultAt = 40, words = 48

    nonisolated(unsafe) static var mem: UnsafeMutablePointer<Int64>! = nil
    /// The tables whose locks are held, a bit each.
    nonisolated(unsafe) static var locked = 0
    nonisolated(unsafe) static var processLocked = false
    nonisolated(unsafe) static var broken = false
    static var replacesInSteps: Bool { broken }
    static var movesInSteps: Bool { broken }
    static var duplicatesInSteps: Bool { broken }
    nonisolated(unsafe) static var brokenTake = false
    static var takeUncounts: Bool { brokenTake }

    static func gate(_ what: String) { if locked == 0, !processLocked { Checker.step(what) } }
    static func get(_ at: Int) -> Int64 {
        let value = mem[at]
        Checker.observe(UInt64(bitPattern: value))
        return value
    }
    static func at(_ t: Int, _ slot: Int, _ field: Int) -> Int { t * tableSize + 3 + slot * 3 + field }

    static func withLock<R>(_ t: Int, _ body: () throws(HandleError) -> R) throws(HandleError) -> R {
        gate("table \(t)")
        Checker.expect(locked < 1 << t, "table \(t)'s lock taken out of order")
        let before = locked
        locked |= 1 << t
        defer { locked = before }
        return try body()
    }
    static func precedes(_ a: Int, _ b: Int) -> Bool { a < b }
    static func slotCount(_ t: Int) -> Int { Int(get(t * tableSize)) }
    static func addSlot(_ t: Int) -> Bool {
        mem[t * tableSize] += 1
        return true
    }
    static func object(_ t: Int, _ slot: Int) -> Int? {
        let held = get(at(t, slot, 0))
        return held == 0 ? nil : Int(held)
    }
    static func rights(_ t: Int, _ slot: Int) -> UInt32 { UInt32(get(at(t, slot, 1))) }
    static func generation(_ t: Int, _ slot: Int) -> UInt32 { UInt32(get(at(t, slot, 2))) }
    static func fill(_ t: Int, _ slot: Int, _ object: Int, _ rights: UInt32) {
        mem[at(t, slot, 0)] = Int64(object)
        mem[at(t, slot, 1)] = Int64(rights)
    }
    static func empty(_ t: Int, _ slot: Int, generation: UInt32) {
        mem[at(t, slot, 0)] = 0
        mem[at(t, slot, 2)] = Int64(generation)
    }
    static func firstFree(_ t: Int) -> Int { Int(get(t * tableSize + 1)) }
    static func setFirstFree(_ t: Int, _ slot: Int) { mem[t * tableSize + 1] = Int64(slot) }
    static func addCount(_ t: Int, _ delta: Int) { mem[t * tableSize + 2] += Int64(delta) }

    static func withTable<R>(of process: Int,
                             _ body: (Int?) throws(HandleError) -> R) throws(HandleError) -> R {
        Checker.expect(locked == 0, "a process's lock taken under a table's")
        gate("process lock")
        processLocked = true
        defer { processLocked = false }
        return try body(process)
    }

    static func kind(_ object: Int) -> Int { 1 }
    static func retain(_ object: Int) {
        gate("retain")
        Checker.expect(get(objectAt + refs) > 0, "retained after the last release")
        mem[objectAt + refs] += 1
    }
    static func release(_ object: Int) {
        gate("release")
        Checker.expect(get(objectAt + refs) > 0, "released once too often")
        mem[objectAt + refs] -= 1
    }
    /// What a handle count says is acted on (a BTI's pins are let go when
    /// it has none): once none, there is never one again.
    static func addHandleCount(_ object: Int, _ delta: Int) {
        if delta > 0 { Checker.expect(get(objectAt + unhandled) == 0, "a handle after the last one went") }
        mem[objectAt + handleCount] += Int64(delta)
        if mem[objectAt + handleCount] == 0 { mem[objectAt + unhandled] = 1 }
    }
    static func closed(_ t: Int, _ value: UInt32, _ object: Int) {
        Checker.expect(!processLocked, "a handle closed under its process's lock")
        gate("closed")
        addHandleCount(object, -1)
        release(object)
    }
    static func taken(_ t: Int, _ value: UInt32, _ object: Int) { gate("taken") }
}

typealias Tables = HandleLife<HandleModel>

@Suite(.serialized)
struct HandleLifeCheckTests {
    typealias M = HandleModel

    /// What an actor does with the handle the object starts with.
    enum Op {
        case close, take, replace, replaceWithMore, duplicate, get, move, moveWithinItsTable

        /// It uses the handle up.
        var consumes: Bool { self != .duplicate && self != .get }
    }

    /// The handle in table 0's first slot.
    static var theHandle: UInt32 { Tables.value(0, 0) }

    static func act(_ op: Op, _ actor: Int) {
        let h = theHandle
        do throws(HandleError) {
            switch op {
            case .close: try Tables.close(0, h)
            case .take:
                // As a channel write: the message counts the handle, and
                // the count it was taken with is given up.
                let (object, _) = try Tables.take(0, h)
                M.gate("in a message")
                M.addHandleCount(object, 1)
                if !M.brokenTake { M.addHandleCount(object, -1) }
                M.mem[M.objectAt + M.held] += 1
            case .replace: _ = try Tables.replace(0, h, rights: M.sameRights)
            case .replaceWithMore: _ = try Tables.replace(0, h, rights: M.other)
            case .duplicate: _ = try Tables.duplicate(0, h, rights: M.sameRights)
            case .get:
                let (object, _) = try Tables.get(0, h, kind: 1, need: 0)
                M.release(object)
            case .move: _ = try Tables.move(h, from: 0, into: 1, need: M.transferRight)
            case .moveWithinItsTable: _ = try Tables.move(h, from: 0, into: 0, need: M.transferRight)
            }
            M.mem[M.resultAt + actor] = 1
        } catch {
            M.mem[M.resultAt + actor] = Int64(error == .badHandle ? 2 : 3)
        }
    }

    static func slots(_ t: Int) -> Int {
        (0..<4).reduce(0) { $0 + (M.mem[M.at(t, $1, 0)] != 0 ? 1 : 0) }
    }

    static func judge(_ ops: [Op], _ done: [Bool]) -> String? {
        if done.contains(false) { return "an actor didn't finish" }
        let results = ops.indices.map { M.mem[M.resultAt + $0] }
        // Only one gets to use it up. (replaceWithMore uses it up and fails.)
        let used = ops.indices.filter { ops[$0].consumes && (results[$0] == 1 || (ops[$0] == .replaceWithMore && results[$0] == 3)) }
        if used.count > 1 { return "the handle was used up \(used.count) times" }
        let live = slots(0) + slots(1)
        let kept = Int(M.mem[M.objectAt + M.held])
        if Int(M.mem[M.objectAt + M.handleCount]) != live + kept {
            return "\(M.mem[M.objectAt + M.handleCount]) handles counted, \(live + kept) held"
        }
        if Int(M.mem[M.objectAt + M.refs]) != live + kept {
            return "\(M.mem[M.objectAt + M.refs]) references, \(live + kept) held"
        }
        let moved = ops.indices.filter { ops[$0] == .move && results[$0] == 1 }.count
        if slots(1) != moved { return "\(slots(1)) handles arrived from \(moved) moves" }
        return nil
    }

    static func check(_ ops: [Op], asItWas: Bool = false, takeAsItWas: Bool = false) -> Checker.Result {
        M.broken = asItWas
        M.brokenTake = takeAsItWas
        let region = UnsafeMutableRawBufferPointer.allocate(byteCount: M.words * 8, alignment: 8)
        defer { region.deallocate() }
        M.mem = region.baseAddress!.assumingMemoryBound(to: Int64.self)
        let model = Checker.Model(
            name: "\(ops)", regions: [region], counters: 1,
            reset: {
                M.locked = 0
                M.processLocked = false
                M.mem[0] = 1  // one slot in table 0
                M.mem[1] = 1
                M.mem[2] = 1
                M.fill(0, 0, 1, M.transferRight | M.duplicate)
                M.mem[M.objectAt + M.refs] = 1
                M.mem[M.objectAt + M.handleCount] = 1
            },
            threads: ops.enumerated().map { actor, op -> () -> Void in { act(op, actor) } },
            final: { done, _ in judge(ops, done) })
        return Checker.check(model)
    }

    static func expectHolds(_ ops: [Op]) {
        let result = check(ops)
        #expect(result.ok, "\(ops): \(result.failure ?? "")")
    }

    static func expectFinds(_ ops: [Op], _ what: String, asItWas: Bool = false, takeAsItWas: Bool = false) {
        let result = check(ops, asItWas: asItWas, takeAsItWas: takeAsItWas)
        #expect(!result.ok, "\(ops): the checker found nothing")
        #expect(result.failure?.contains(what) == true, "\(ops): \(result.failure ?? "")")
    }

    @Test func oneStepOperations() {
        for op: Op in [.close, .take, .replace, .replaceWithMore, .duplicate, .get, .move, .moveWithinItsTable] {
            Self.expectHolds([op])
        }
        Self.expectHolds([.close, .close])
        Self.expectHolds([.close, .take])
        Self.expectHolds([.get, .close])
        Self.expectHolds([.replace, .get])
    }

    /// Of replace and another call using the handle up, one gets it; done in
    /// steps, both did.
    @Test func replaceUsesTheHandleUp() {
        for ops: [Op] in [[.replace, .replace], [.replace, .close], [.replace, .take], [.replaceWithMore, .replace]] {
            Self.expectHolds(ops)
        }
        for ops: [Op] in [[.replace, .replace], [.replace, .close], [.replace, .take]] {
            Self.expectFinds(ops, "used up 2 times", asItWas: true)
        }
    }

    /// A duplicate racing a close either comes first or finds no handle;
    /// done in steps, it gave a handle to an object that had none left.
    @Test func duplicateAndClose() {
        for ops: [Op] in [[.duplicate, .close], [.duplicate, .replaceWithMore], [.duplicate, .duplicate]] {
            Self.expectHolds(ops)
        }
        Self.expectFinds([.duplicate, .close], "after the last one went", asItWas: true)
    }

    /// A handle on its way into a message is still a handle; uncounted on
    /// the way, its object briefly had none.
    @Test func takenHandleStillCounts() {
        Self.expectHolds([.take])
        Self.expectHolds([.take, .duplicate])
        Self.expectFinds([.take], "after the last one went", takeAsItWas: true)
    }

    /// So of a move; done in steps, one that failed left its copy behind.
    @Test func moveUsesTheHandleUp() {
        for ops: [Op] in [[.move, .move], [.move, .close], [.move, .replace], [.moveWithinItsTable, .close],
                          [.moveWithinItsTable, .moveWithinItsTable]] {
            Self.expectHolds(ops)
        }
        Self.expectFinds([.move, .move], "handles arrived", asItWas: true)
        Self.expectFinds([.move, .close], "handles arrived", asItWas: true)
    }
}
