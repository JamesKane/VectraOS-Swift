// SPDX-License-Identifier: BSD-3-Clause

import CKernel
import Fmt
import Synchronization

/// The user calls' object allocations with the heap failing: each call that
/// makes one of these is run with its first, then its second, then each
/// later allocation failing, until it makes none that fails. Every failure
/// must be NO_MEMORY, with nothing left behind. (The growth of a Swift
/// array, which traps, isn't failed.) Panics on failure.
enum HeapFaultSelfTest {
    /// What a call under test made, to be undone. (Not a closure: one
    /// that escapes is allocated and counted.)
    private enum Made {
        case object(ObjectPointer)
        case process(ObjectPointer, vmar: ObjectPointer)
        case futex(FutexPointer)
        case wait(ExceptionWaitPointer)
        case context(SchedContextPointer)
        case counters
        case nothing  // already undone

        func undo() {
            switch self {
            case .object(let object):
                object.release()
            case .process(let process, let vmar):
                vmar.release()
                process.release()
            case .futex(let futex):
                futex.free()
            case .wait(let wait):  // the thread's reference and the object's
                wait.release()
                wait.release()
            case .context(let context):
                Scheduler.destroyContext(context)
            case .counters:
                Pmu.disableThread()
            case .nothing:
                break
            }
        }
    }

    private static let nothing: Thread.Entry = { _ in 0 }

    static func run(_ console: Uart) {
        var failures = 0
        failures += sweep(console, "port_create") { () throws(Status) in .object(try Ports.create()) }
        failures += sweep(console, "process_create") { () throws(Status) in
            let made = try Processes.create(job: Processes.rootJob)
            return .process(made.process, vmar: made.vmar)
        }
        do throws(Status) {
            let made = try Processes.create(job: Processes.rootJob)
            failures += sweep(console, "thread_create") { () throws(Status) in
                .object(try Processes.createThread(process: made.process))
            }
            Made.process(made.process, vmar: made.vmar).undo()
        } catch {
            panic("heap faults: no process")
        }
        do throws(Status) {
            let table = HandleTable.forTest()  // the pager needs a handle
            let handle = try table.add(try Pagers.create(), rights: .inspect)
            let pager = try table.get(handle)
            failures += sweep(console, "pager_create_vmo") { () throws(Status) in
                // A port each time: a VMO that was attached and goes leaves
                // its COMPLETE packet there.
                let port = try Ports.create()
                defer { port.release() }
                return .object(try Pagers.createVmo(pager.object, port: port, key: 1, size: KernelLayout.pageSize,
                                                    vmoSize: KernelLayout.pageSize, trapDirty: false))
            }
        } catch {
            panic("heap faults: no pager")
        }
        // A handle table that grows twice under them.
        failures += sweep(console, "handle table") { () throws(Status) in
            let table = try HandleTable()
            let port = try Ports.create()
            let first: UInt32
            do throws(Status) {
                first = try table.add(port, rights: .duplicate)
            } catch {
                port.release()
                throw error
            }
            for _ in 0..<20 { _ = try table.duplicate(first, rights: .sameRights) }
            return .nothing
        }
        failures += sweep(console, "futex record") { () throws(Status) in
            guard let futex = FutexPointer.allocate(aspace: 1, address: 8) else { throw .noMemory }
            return .futex(futex)
        }
        failures += sweep(console, "exception wait") { () throws(Status) in
            guard let wait = ExceptionWaitPointer.allocate() else { throw .noMemory }
            return .wait(wait)
        }
        failures += sweep(console, "account_create") { () throws(Status) in
            .object(try Accounts.create(limit: KernelLayout.pageSize, warning: 0, critical: 0))
        }
        // Most of CPU 0: a failure that kept its admission would have the
        // next try refused.
        failures += sweep(console, "deadline context") { () throws(Status) in
            do throws(AdmissionRefusal) {
                let params = DeadlineParams(capacity: 6_000_000, period: 10_000_000)
                return .context(try Scheduler.admit(params, affinity: 1, account: nil, reservation: 0))
            } catch {
                throw error == .noMemory ? .noMemory : .noResources
            }
        }
        failures += sweep(console, "thread_start") { () throws(Status) in
            do throws(VmError) {
                let handle = try Scheduler.spawn("heapf", extendedState: true, nothing, 0)
                _ = handle.join()
                return .nothing
            } catch {
                throw .noMemory
            }
        }
        if Pmu.kind != UInt32(CROI_PMU_KIND_NONE) {
            failures += sweep(console, "thread counters") { () throws(Status) in
                var events = InlineArray<4, UInt32>(repeating: 0)
                events[0] = UInt32(CROI_PMU_CYCLES)
                try Pmu.enableThread(events, count: 1)
                return .counters
            }
        }
        console.write("  heapf:  ")
        console.write(decimal: UInt64(failures))
        console.write(" failed allocations in user calls, each NO_MEMORY and nothing left\n")
    }

    /// Runs `make` once per allocation it makes, failing that one. The
    /// number of failures.
    private static func sweep(_ console: Uart, _ name: StaticString, _ make: () throws(Status) -> Made) -> Int {
        // One run first, so that slabs and tables it grows are there.
        do throws(Status) { try make().undo() } catch { fail(console, name, "failed with the heap whole") }
        var after = 0
        while true {
            let objects = Objects.live.load(ordering: .relaxed)
            let aspaces = UserAspaces.live.load(ordering: .relaxed)
            let bytes = heap.bytesInUse
            HeapFaults.arm(after: after)
            var status: Status? = nil
            var made: Made? = nil
            do throws(Status) { made = try make() } catch { status = error }
            let fired = HeapFaults.disarm()
            made?.undo()
            guard fired else {
                if status != nil { fail(console, name, "failed with no allocation failed") }
                if after == 0 { fail(console, name, "made no allocation to fail") }
                return after
            }
            if status != .noMemory { fail(console, name, "a failed allocation wasn't NO_MEMORY") }
            if Objects.live.load(ordering: .relaxed) != objects || UserAspaces.live.load(ordering: .relaxed) != aspaces {
                fail(console, name, "a failure left an object")
            }
            if heap.bytesInUse != bytes { fail(console, name, "a failure left heap memory") }
            after += 1
        }
    }

    private static func fail(_ console: Uart, _ name: StaticString, _ what: StaticString) -> Never {
        console.write("  heapf:  ")
        console.write(utf8: unsafe Span(_unsafeStart: name.utf8Start, count: name.utf8CodeUnitCount))
        console.write(": ")
        console.write(utf8: unsafe Span(_unsafeStart: what.utf8Start, count: what.utf8CodeUnitCount))
        console.write("\n")
        panic("heap faults: self-test failed")
    }
}
