// SPDX-License-Identifier: BSD-3-Clause

import CroiRuntime

/// More live address spaces than there are ASIDs (255 on arm64, and on rv64
/// where the hart has them): process_create refuses with NO_MEMORY, and
/// works again once some have gone. Run with the objects suite, which lends
/// its job.
enum ProcessLimitChecks {
    static func run(in job: borrowing Handle) {
        var processes = InlineArray<300, UInt32>(repeating: 0)
        var vmars = InlineArray<300, UInt32>(repeating: 0)
        var made = 0
        var refused: Int64 = 0
        while made < processes.count {
            let status = create(in: job, &processes[made], &vmars[made])
            if status != 0 {
                refused = status
                break
            }
            made += 1
        }
        for i in 0..<made {
            check(Sys.call(CROI_SYS_TASK_KILL, UInt64(processes[i])), is: 0, "killing it")
            _ = croi_handle_close(processes[i])
            _ = croi_handle_close(vmars[i])
        }
        check(refused == 0 || refused == Status.noMemory, "refused for want of an ASID, or not at all")
        check(made > 200, "most of them were made")
        var process: UInt32 = 0, vmar: UInt32 = 0
        check(create(in: job, &process, &vmar), is: 0, "and again once they have gone")
        _ = Sys.call(CROI_SYS_TASK_KILL, UInt64(process))
        _ = croi_handle_close(process)
        _ = croi_handle_close(vmar)
    }

    static func create(in job: borrowing Handle, _ process: inout UInt32, _ vmar: inout UInt32) -> Int64 {
        let name: StaticString = "many"
        return unsafe Sys.call(CROI_SYS_PROCESS_CREATE, job.arg, UInt64(UInt(bitPattern: name.utf8Start)), 4, 0,
                               Sys.address(&process), Sys.address(&vmar))
    }
}
