// SPDX-License-Identifier: BSD-3-Clause

import ModelCheck
import Testing
import TlbLife

/// Two calls from CPU 0 while CPU 2 comes up (lib/tlblife/IpiLife.swift, the
/// file the kernel compiles). A CPU that is posted runs whatever the mailbox
/// then holds and counts itself off. Each call must see every CPU it counted
/// run its function before it returns, and must return. Doorbell 0 counts
/// answers; 1 and 2 are those CPUs' interrupts.
enum Mailbox: IpiWorld {
    // Words: CPU 1 and 2 ready, their pending bits, the function published,
    // how many are still to answer, what each CPU last ran, the targets.
    static let ready = 0, pending = 3, function = 6, remaining = 7, ran = 8, counted = 11, words = 12
    nonisolated(unsafe) static var mem: UnsafeMutablePointer<Int>! = nil
    nonisolated(unsafe) static var twice = false

    static var cpuCount: Int { 3 }
    static var current: Int { 0 }
    static var scansTwice: Bool { twice }

    static func get(_ at: Int) -> Int {
        let value = mem[at]
        Checker.observe(UInt64(bitPattern: Int64(value)))
        return value
    }

    static func isReady(_ cpu: Int) -> Bool {
        Checker.step("ready?")
        return get(ready + cpu) != 0
    }
    static func claim() {}
    static func unclaim() {}
    static func publish(targets: Int) {
        Checker.step("publish")
        mem[function] += 1
        mem[remaining] = targets
        mem[counted] = targets
    }
    static func post(_ cpu: Int) {
        Checker.step("post")
        mem[pending + cpu] = 1
        Checker.kernelAdd(cpu)
    }
    static func waitForAnswers() {
        // A model thread can't spin: wait for the targets' answers.
        while true {
            let seen = Checker.kernelLoad(0)
            Checker.step("answered?")
            if get(Self.remaining) <= 0 { return }
            Checker.kernelWaitAbove(0, seen)
        }
    }

    /// Takes the interrupt after the `seen`th, once it is sent.
    static func serve(_ cpu: Int, after seen: Int64) {
        Checker.kernelWaitAbove(cpu, seen)
        Checker.step("interrupt")
        guard get(pending + cpu) != 0 else { return }
        mem[pending + cpu] = 0
        mem[ran + cpu] = mem[function]
        mem[remaining] -= 1
        Checker.kernelAdd(0)
    }

    static func caller() {
        for round in 1...2 {
            let count = IpiLife<Mailbox>.call(cpus: 0b110, publish: Mailbox.publish)
            let answered = (1...2).filter { get(ran + $0) == round }.count
            Checker.expect(answered >= count, "call \(round) returned with \(count - answered) of \(count) not run")
        }
    }
}

extension TlbModels {
@Suite struct Calls {
    static func check(twice: Bool) -> Checker.Result {
        Mailbox.twice = twice
        let region = UnsafeMutableRawBufferPointer.allocate(byteCount: Mailbox.words * 8, alignment: 8)
        defer { region.deallocate() }
        Mailbox.mem = region.baseAddress!.assumingMemoryBound(to: Int.self)
        let model = Checker.Model(
            name: "a cross-CPU call", regions: [region], counters: 3,
            reset: {
                for i in 0..<Mailbox.words { Mailbox.mem[i] = 0 }
                Mailbox.mem[Mailbox.ready + 1] = 1
            },
            threads: [
                { Mailbox.caller() },
                { Mailbox.serve(1, after: 0); Mailbox.serve(1, after: 1) },
                {
                    Checker.step("come up")
                    Mailbox.mem[Mailbox.ready + 2] = 1
                    Mailbox.serve(2, after: 0)
                    Mailbox.serve(2, after: 1)
                },
            ],
            // The others wait for interrupts that may never come.
            final: { done, _ in done[0] ? nil : "a call never returned" })
        return Checker.check(model)
    }

    @Test func everyCountedCpuHasRunIt() {
        let result = Self.check(twice: false)
        #expect(result.ok, "\(result.failure ?? "")")
    }

    @Test func oneScanIsNeeded() {
        #expect(Self.check(twice: true).failure != nil, "scanning twice: nothing found")
    }
}
}
