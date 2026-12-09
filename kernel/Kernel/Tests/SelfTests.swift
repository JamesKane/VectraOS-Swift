// SPDX-License-Identifier: BSD-3-Clause

import CKernel

/// What a boot tests (D125). Nothing unless the command line's `croi.test=`
/// names it, so a plain boot is a production boot. It takes a
/// comma-separated list: `all`; the groups `boot` (kernel_main's checks
/// before the scheduler), `kernel` (the in-kernel self-tests), `programs`
/// (the test programs' modes) and `suites` (every Swift suite); or a
/// suite by its name (`drivers`, `interrupts`, ...).
enum SelfTests {
    /// Any test at all: also the debugging syscalls and test hooks.
    nonisolated(unsafe) private(set) static var enabled = false
    nonisolated(unsafe) private(set) static var boot = false
    nonisolated(unsafe) private(set) static var kernel = false
    nonisolated(unsafe) private(set) static var programs = false

    static func configure() {
        enabled = BootOptions.listed(in: "croi.test=") { _ in true }
        boot = wants("boot")
        kernel = wants("kernel")
        programs = wants("programs")
    }

    /// Whether `croi.test=` names `name`, or `all`.
    static func wants(_ name: StaticString) -> Bool {
        wants(unsafe Span(_unsafeStart: name.utf8Start, count: name.utf8CodeUnitCount))
    }

    static func wants(_ name: Span<UInt8>) -> Bool {
        BootOptions.listed(in: "croi.test=") { item in same(item, "all") || same(item, name) }
    }

    /// Whether the suite `name` runs: named, `suites`, or `all`.
    static func wantsSuite(_ name: StaticString) -> Bool {
        wantsSuite(unsafe Span(_unsafeStart: name.utf8Start, count: name.utf8CodeUnitCount))
    }

    static func wantsSuite(_ name: Span<UInt8>) -> Bool {
        BootOptions.listed(in: "croi.test=") { item in same(item, "all") || same(item, "suites") || same(item, name) }
    }

}

/// `Scheduler.spawn` for the self-tests, where failing is fatal.
func spawnOrPanic(_ failure: StaticString, _ name: StaticString, cpu: Int? = nil,
                  priority: Int = Thread.defaultPriority, context: SchedContextPointer? = nil,
                  extendedState: Bool = false, reservation: UInt32 = 0,
                  _ entry: Thread.Entry, _ argument: UInt64) -> ThreadHandle {
    do throws(VmError) {
        return try Scheduler.spawn(name, cpu: cpu, priority: priority, context: context, extendedState: extendedState,
                                   reservation: reservation, entry, argument)
    } catch {
        panic(failure)
    }
}

/// What `body` threw, if anything.
func status(_ body: () throws(Status) -> Void) -> Status? {
    do throws(Status) {
        try body()
        return nil
    } catch {
        return error
    }
}
