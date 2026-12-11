// SPDX-License-Identifier: BSD-3-Clause

import CKernel
import Fmt

/// The boot's test stages in a release build (D209): none. Tests/Stages.swift
/// is the debug build's form.
enum KernelTests {
    static var enabled: Bool { false }
    static var hooksAllowed: Bool { false }
    static func configure() {}

    /// The end of the boot's command line report.
    static func endCommandLine(_ console: Uart) {
        console.write("\n")
        if BootOptions.listed(in: "croi.test=", { _ in true }) {
            console.write("  test:   croi.test= ignored: a release build has no tests\n")
        }
    }

    static func afterPmmInit() {}
    static func afterPmm(_ console: Uart) {}
    static func afterVm(_ console: Uart) {}
    static func secondary(identityOk: Bool) -> UInt32 { 0 }
    static func cpusOnline(_ online: Int, _ console: Uart) {}
    static func allCpusReady(_ online: Int, _ console: Uart) {}
    static func afterExtendedState(_ console: Uart) {}
    static func beforeUserboot(_ console: Uart) {}
}

/// Injected heap failures are a debug build's (Tests/Stages.swift).
enum HeapFaults {
    static func fails() -> Bool { false }
}

/// Injected page-table allocation failures too.
enum TableFaults {
    static func fails() -> Bool { false }
}

/// Recording which statuses calls return is a debug build's too.
enum SyscallStatuses {
    static func record(_ number: UInt64, _ result: Int64) {}
}
