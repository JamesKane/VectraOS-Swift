import CroiRuntime

/// The syscall boundary (kernel/Kernel/User), from a review: arguments
/// refused rather than ignored, and error paths that leave nothing behind.
/// A failed expectation is printed and the suite goes on, so one boot
/// shows them all; it exits 1 if any failed.
enum BoundarySuite {
    nonisolated(unsafe) private static var failures = 0

    static func run() {
        let root = Handle(adopting: td_startup_take(croi_pa_hnd(UInt32(CROI_PA_RESOURCE), 0)))
        let jobs = Handle(adopting: td_startup_take(croi_pa_hnd(UInt32(CROI_PA_JOB_DEFAULT), 0)))
        protectOptions()
        pinWithoutPermissions(root)
        callReplyUnwritten()
        #if arch(arm64)
        badHandlePolicy(root, jobs)
        #endif
        fullTable(jobs)
        guard failures == 0 else {
            print("swift: boundary: \(failures) expectations failed")
            td_exit(1)
        }
        print("swift: boundary passed")
    }

    private static func expect(_ got: Int64, is want: Int64, _ name: StaticString) {
        guard got != want else { return }
        failures += 1
        print("swift: boundary: FAILED (got \(got), want \(want)), the line below")
        unsafe td_log_write(UInt8(CROI_LOG_ERROR), name.utf8Start, name.utf8CodeUnitCount)
    }

    /// vmar_protect refuses an option it doesn't know, as vmar_map does.
    static func protectOptions() {
        let vmo = Handle(vmo: pageSize)
        let mapping = Mapping(vmo, length: pageSize)
        var range = croi_vmar_range_t(addr: mapping.address, len: pageSize,
                                      options: UInt32(CROI_VM_PERM_READ) | 1 << 20, status: 1)
        _ = Sys.call(CROI_SYS_VMAR_PROTECT, UInt64(td_runtime_vmar_root), Sys.address(&range), 1)
        expect(Int64(range.status), is: Status.invalidArgs, "vmar_protect with an unknown option bit")
    }

    /// bti_pin with no permission bit is refused (Zircon's iommu: perms 0
    /// is INVALID_ARGS). Accepted, the device may read through a VMO handle
    /// with no READ right.
    static func pinWithoutPermissions(_ root: borrowing Handle) {
        let system = InterruptSuite.resource(root, UInt32(CROI_RSRC_KIND_SYSTEM), UInt64(CROI_RSRC_SYSTEM_IOMMU_BASE), 1)
        var desc: UInt8 = 0
        var raw: UInt32 = 0
        check(Sys.call(CROI_SYS_IOMMU_CREATE, system.arg, UInt64(CROI_IOMMU_TYPE_STUB), Sys.address(&desc), 1,
                       Sys.address(&raw)) == 0, "the stub IOMMU")
        let iommu = Handle(adopting: raw)
        check(Sys.call(CROI_SYS_BTI_CREATE, iommu.arg, 0, 0x7E, Sys.address(&raw)) == 0, "a BTI")
        let bti = Handle(adopting: raw)
        let vmo = Handle(vmo: pageSize)
        let unreadable = Handle(duplicating: vmo, rights: UInt32(CROI_RIGHTS_BASIC | CROI_RIGHT_MAP))
        var address: UInt64 = 0
        var pmt: UInt32 = 0
        let status = Sys.call(CROI_SYS_BTI_PIN, bti.arg, unreadable.arg | 1 << 32, 0, pageSize,
                              Sys.address(&address), Sys.address(&pmt))
        expect(status, is: Status.invalidArgs, "bti_pin with no permission, a VMO handle without READ")
        if status == 0 { _ = Sys.call(CROI_SYS_PMT_UNPIN, UInt64(pmt)) }
        _ = consume iommu
    }

    // MARK: channel_call

    nonisolated(unsafe) private static var actualPage: UInt64 = 0
    nonisolated(unsafe) private static var given: UInt32 = 0

    /// A channel_call whose actual-bytes word stops being writable while
    /// it waits fails, and keeps nothing of the reply: the handle in the
    /// reply is closed.
    static func callReplyUnwritten() {
        var ends: (UInt32, UInt32) = (0, 0)
        check(Sys.call(CROI_SYS_CHANNEL_CREATE, 0, Sys.address(&ends.0), Sys.address(&ends.1)) == 0, "a channel")
        let client = Handle(adopting: ends.0), server = Handle(adopting: ends.1)
        let counter = Handle(creating: CROI_SYS_COUNTER_CREATE)
        var copy: UInt32 = 0
        check(Sys.duplicate(counter.arg, UInt64(CROI_RIGHT_SAME_RIGHTS), &copy) == 0, "a copy to send")
        given = copy
        let page = Mapping(Handle(vmo: pageSize), length: pageSize)
        actualPage = page.address
        let thread = Thread({ BoundarySuite.serve($0) }, server.arg)
        var request: (UInt32, UInt32) = (0, 0)
        var replyBytes: (UInt64, UInt64) = (0, 0)
        var replyHandles: UInt32 = 0
        var actualHandles: UInt32 = 0
        var args = croi_channel_call_args_t(wr_bytes: Sys.address(&request), wr_handles: 0,
                                            rd_bytes: Sys.address(&replyBytes), rd_handles: Sys.address(&replyHandles),
                                            wr_num_bytes: 8, wr_num_handles: 0, rd_num_bytes: 16, rd_num_handles: 1)
        let status = Sys.call(CROI_SYS_CHANNEL_CALL, client.arg, 0, Sys.now() + 3_000_000_000, Sys.address(&args),
                              actualPage, Sys.address(&actualHandles))
        expect(status, is: Status.invalidArgs, "channel_call with a read-only actual_bytes")
        thread.join()
        _ = consume client  // no channel is left to hold a queued reply
        _ = consume server
        var count = croi_info_handle_count_t()
        check(Sys.call(CROI_SYS_OBJECT_GET_INFO, counter.arg, UInt64(CROI_INFO_HANDLE_COUNT), Sys.address(&count),
                       UInt64(MemoryLayout<croi_info_handle_count_t>.size)) == 0, "the counter's handle count")
        expect(Int64(count.handle_count), is: 1, "the reply's handle after the failed call")
    }

    /// The server of callReplyUnwritten.
    private static func serve(_ channel: UInt64) -> Never {
        let handle = Handle(adopting: UInt32(truncatingIfNeeded: channel))  // never closed: the thread exits
        _ = Port.signals(of: handle, UInt32(CROI_SIGNAL_READABLE), deadline: Sys.now() + 3_000_000_000)
        var request: (UInt32, UInt32) = (0, 0)
        var actual: UInt64 = 0
        check(Sys.readChannel(handle.arg, 0, bytes: Sys.address(&request), handles: 0, capacity: 8, &actual) == 0,
              "the request")
        check(croi_vmar_protect(td_runtime_vmar_root, UInt32(CROI_VM_PERM_READ), actualPage, pageSize) == 0,
              "the caller's word made read only")
        var reply: (UInt32, UInt32) = (request.0, 0)
        var sent = given
        check(Sys.writeChannel(handle.arg, bytes: Sys.address(&reply), count: 8, handles: Sys.address(&sent),
                               handleCount: 1) == 0, "the reply")
        Thread.exit()
    }

    // MARK: The BAD_HANDLE policy

    #if arch(arm64)
    /// A job's BAD_HANDLE policy holds for a bad handle in a batch item as
    /// for one given to a call alone.
    static func badHandlePolicy(_ root: borrowing Handle, _ parent: borrowing Handle) {
        var raw: UInt32 = 0
        check(Sys.call(CROI_SYS_JOB_CREATE, parent.arg, 0, Sys.address(&raw)) == 0, "a job")
        let job = Handle(adopting: raw)
        var policy = croi_policy_basic_t(condition: UInt32(CROI_POL_BAD_HANDLE), policy: UInt32(CROI_POL_ACTION_KILL))
        check(Sys.call(CROI_SYS_JOB_SET_POLICY, job.arg, UInt64(CROI_JOB_POL_ABSOLUTE), 0, Sys.address(&policy), 1) == 0,
              "BAD_HANDLE kills")
        expect(returnCode(root, job, calling: CROI_SYS_HANDLE_CLOSE), is: Int64(CROI_TASK_RETCODE_POLICY_KILL),
               "handle_close of a bad handle")
        expect(returnCode(root, job, calling: CROI_SYS_COUNTER_ADD), is: Int64(CROI_TASK_RETCODE_POLICY_KILL),
               "counter_add to a bad handle")
    }

    /// A process in `job` that makes call `number` with (a one-item array
    /// holding a handle that is nothing, 1), then exits 7: its return code.
    private static func returnCode(_ root: borrowing Handle, _ job: borrowing Handle, calling number: UInt64) -> Int64 {
        let words: InlineArray<13, UInt32> = [
            0xd10103ff, 0xaa0103f3, 0x529fff89, 0x72bfffe9, 0xa9007fe9, 0x910003e0, 0xd2800021, 0xaa1303f0,
            0xd4000001, 0xd28000e0, 0xd28007f0, 0xd4000001, 0x14000000,
        ]
        let code = Handle(vmo: pageSize)
        do {
            let mapping = Mapping(code, length: pageSize)
            for i in 0..<words.count {
                unsafe UnsafeMutablePointer<UInt32>(bitPattern: UInt(mapping.address) + UInt(i * 4))!.pointee = words[i]
            }
        }
        check(Sys.call(CROI_SYS_VMO_OP_RANGE, code.arg, UInt64(CROI_VMO_OP_CACHE_SYNC), 0, pageSize) == 0,
              "the code to instruction fetch")
        var duplicate: UInt32 = 0, raw: UInt32 = 0
        check(Sys.duplicate(code.arg, UInt64(CROI_RIGHT_SAME_RIGHTS), &duplicate) == 0, "a copy to make executable")
        check(Sys.call(CROI_SYS_VMO_REPLACE_AS_EXECUTABLE, UInt64(duplicate), root.arg, Sys.address(&raw)) == 0,
              "executable")
        let executable = Handle(adopting: raw)
        let name: StaticString = "bad"
        var process: UInt32 = 0, vmar: UInt32 = 0, thread: UInt32 = 0
        check(unsafe Sys.call(CROI_SYS_PROCESS_CREATE, job.arg, UInt64(UInt(bitPattern: name.utf8Start)), 3, 0,
                              Sys.address(&process), Sys.address(&vmar)) == 0, "a process")
        let child = Handle(adopting: process), space = Handle(adopting: vmar)
        check(unsafe Sys.call(CROI_SYS_THREAD_CREATE, child.arg, UInt64(UInt(bitPattern: name.utf8Start)), 3, 0,
                              Sys.address(&thread)) == 0, "its thread")
        let first = Handle(adopting: thread)
        var pc: UInt64 = 0, stack: UInt64 = 0
        check(unsafe croi_vmar_map(space.raw, UInt32(CROI_VM_PERM_READ | CROI_VM_PERM_EXECUTE), 0, executable.raw, 0,
                                   pageSize, &pc) == 0, "the code mapped")
        let memory = Handle(vmo: pageSize)
        check(unsafe croi_vmar_map(space.raw, UInt32(CROI_VM_PERM_READ | CROI_VM_PERM_WRITE), 0, memory.raw, 0,
                                   pageSize, &stack) == 0, "a stack")
        check(Sys.call(CROI_SYS_PROCESS_START, child.arg, first.arg, pc, stack + pageSize, 0, number) == 0, "started")
        let terminated = UInt32(CROI_SIGNAL_TASK_TERMINATED)
        check(Port.signals(of: child, terminated, deadline: Sys.now() + 3_000_000_000) & terminated != 0, "it ends")
        var info = croi_info_process_t()
        check(Sys.call(CROI_SYS_OBJECT_GET_INFO, child.arg, UInt64(CROI_INFO_PROCESS), Sys.address(&info),
                       UInt64(MemoryLayout<croi_info_process_t>.size)) == 0, "its return code")
        return info.return_code
    }
    #endif

    // MARK: A full handle table

    /// With one slot left, a call that makes two handles fails and keeps
    /// neither; with none, a vmar_allocate that fails leaves no region.
    static func fullTable(_ jobs: borrowing Handle) {
        let root = UInt64(td_runtime_vmar_root)
        var raw: UInt32 = 0
        var base: UInt64 = 0
        check(Sys.call(CROI_SYS_VMAR_ALLOCATE, root, 0, 4 * pageSize, Sys.address(&raw), Sys.address(&base)) == 0,
              "a region to allocate in")
        let region = Handle(adopting: raw)
        let counter = Handle(creating: CROI_SYS_COUNTER_CREATE)
        let store = Mapping(Handle(vmo: 4 << 20), length: 4 << 20)
        let values = unsafe UnsafeMutablePointer<UInt32>(bitPattern: UInt(store.address))!
        var held = 0
        var items = InlineArray<64, croi_handle_duplicate_item_t>(repeating: croi_handle_duplicate_item_t(
            handle: counter.raw, rights: UInt32(CROI_RIGHT_SAME_RIGHTS), options: 0, out: 0, status: 0, reserved: 0))
        while true {
            let done = Sys.call(CROI_SYS_HANDLE_DUPLICATE, Sys.address(&items), 64)
            check(done >= 0, "duplicating")
            for i in 0..<Int(done) {
                unsafe values[held] = items[i].out
                held += 1
            }
            if done < 64 { break }
        }
        func release() {
            held -= 1
            check(croi_handle_close(unsafe values[held]) == 0, "a slot freed")
        }
        func slotFree(_ name: StaticString) {
            var out: UInt32 = 0
            let status = Sys.duplicate(counter.arg, UInt64(CROI_RIGHT_SAME_RIGHTS), &out)
            expect(status, is: 0, name)
            if status == 0 {
                unsafe values[held] = out
                held += 1
            }
        }

        release()
        var a: UInt32 = 0, b: UInt32 = 0
        check(Sys.call(CROI_SYS_CHANNEL_CREATE, 0, Sys.address(&a), Sys.address(&b)) < 0, "channel_create, one slot")
        slotFree("the slot after a failed channel_create")

        release()
        let name: StaticString = "full"
        var process: UInt32 = 0, vmar: UInt32 = 0
        check(unsafe Sys.call(CROI_SYS_PROCESS_CREATE, jobs.arg, UInt64(UInt(bitPattern: name.utf8Start)), 4, 0,
                              Sys.address(&process), Sys.address(&vmar)) < 0, "process_create, one slot")
        slotFree("the slot after a failed process_create")

        var out: UInt32 = 0
        var at: UInt64 = 0
        let parent = region.arg | UInt64(CROI_VM_SPECIFIC) << 32
        check(Sys.call(CROI_SYS_VMAR_ALLOCATE, parent, 0, pageSize, Sys.address(&out), Sys.address(&at)) < 0,
              "vmar_allocate, no slot")
        release()
        expect(Sys.call(CROI_SYS_VMAR_ALLOCATE, parent, 0, pageSize, Sys.address(&out), Sys.address(&at)), is: 0,
               "the range after a failed vmar_allocate")
        while held > 0 { release() }
    }
}

/// Calls that recurse in the kernel once per level of a tree the caller
/// builds. Each is a suite of its own: a kernel that overflows its stack
/// takes the boot with it.
enum BoundaryDepthSuite {
    static var depth: Int { 2000 }

    /// PROCESS_MAPS of a process whose VMARs nest `depth` deep.
    static func maps() {
        var parent = UInt64(td_runtime_vmar_root)
        var options: UInt64 = 0
        for i in 0..<depth {
            var out: UInt32 = 0
            var at: UInt64 = 0
            let status = Sys.call(CROI_SYS_VMAR_ALLOCATE, parent | options << 32, 0, pageSize, Sys.address(&out),
                                  Sys.address(&at))
            if status != 0 && i > 0 {
                // A depth limit is one fix: walk what it let be built.
                print("swift: boundary: nesting refused (\(status))")
                break
            }
            check(status == 0, "a nested region")
            if i > 0 { _ = croi_handle_close(UInt32(truncatingIfNeeded: parent)) }
            parent = UInt64(out)
            options = UInt64(CROI_VM_SPECIFIC)
        }
        print("swift: boundary: nested, asking for the maps")
        var actual: UInt64 = 0, avail: UInt64 = 0
        check(Sys.call(CROI_SYS_OBJECT_GET_INFO, UInt64(td_runtime_process_self), UInt64(CROI_INFO_PROCESS_MAPS), 0, 0,
                       Sys.address(&actual), Sys.address(&avail)) == 0, "the maps")
        print("swift: boundary maps passed")
        td_exit(0x600D)
    }

    /// TASK_RUNTIME of a job with `depth` generations under it.
    static func jobs() {
        let top = Handle(adopting: td_startup_take(croi_pa_hnd(UInt32(CROI_PA_JOB_DEFAULT), 0)))
        var first: UInt32 = 0
        check(Sys.call(CROI_SYS_JOB_CREATE, top.arg, 0, Sys.address(&first)) == 0, "a job")
        var parent = first
        for _ in 0..<depth {
            var out: UInt32 = 0
            let status = Sys.call(CROI_SYS_JOB_CREATE, UInt64(parent), 0, Sys.address(&out))
            if status != 0 {
                // A height limit is the fix: walk what it let be built.
                print("swift: boundary: nesting refused (\(status))")
                break
            }
            if parent != first { _ = croi_handle_close(parent) }
            parent = out
        }
        print("swift: boundary: nested, asking for the runtime")
        var info = croi_info_task_runtime_t()
        check(Sys.call(CROI_SYS_OBJECT_GET_INFO, UInt64(first), UInt64(CROI_INFO_TASK_RUNTIME), Sys.address(&info),
                       UInt64(MemoryLayout<croi_info_task_runtime_t>.size)) == 0, "the runtime")
        print("swift: boundary jobs passed")
        td_exit(0x600D)
    }
}
