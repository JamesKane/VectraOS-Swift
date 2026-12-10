import CKernel
import PageTables

/// object_get_info. The task and VMO topics (Zircon's numbers, layouts and
/// rights; task.h, vmo.h), each in its current layout only (D136), take
/// Zircon's actual and avail as the fifth and sixth arguments (optional):
/// fixed-size topics write 1 and 1 (actual 0 when the buffer is short, then
/// BUFFER_TOO_SMALL); list topics fill what fits and give the total, never
/// BUFFER_TOO_SMALL. The older topics take neither pointer. Snapshots:
/// things may change as they are read.
extension Syscalls {
    /// object_get_info. The topics here are fixed-size and write no actual
    /// or avail; `taskInfo`'s (tried first) write both.
    static func objectInfo(_ a: InlineArray<6, UInt64>, _ table: borrowing HandleTable) throws(Status) {
        if try taskInfo(a, table) { return }  // K13e's topics
        let handle = UInt32(truncatingIfNeeded: a[0])
        switch a[1] {
        case UInt64(CROI_INFO_VMAR):
            try answer(a[2], a[3]) { () throws(Status) -> croi_info_vmar_t in
                let vmar = try table.get(handle, type: .vmar, rights: .inspect)
                let v = VmarPointer(object: vmar.object).info
                return croi_info_vmar_t(base: v.base, len: v.size)
            }
        case UInt64(CROI_INFO_TASK_STATS):
            try answer(a[2], a[3]) { () throws(Status) -> croi_info_task_stats_t in
                let process = try table.get(handle, type: .process, rights: .inspect)
                let record = ProcessPointer(object: process.object).pointee.aspaceRecord
                do throws(VmError) {
                    return try UserAspace.withView(record) { (aspace: borrowing UserAspace) throws(VmError) in
                        try aspace.taskStats()
                    }
                } catch {
                    throw .badState  // the process is gone
                }
            }
        case UInt64(CROI_INFO_KMEM_STATS):
            try answer(a[2], a[3]) { () throws(Status) -> croi_info_kmem_stats_t in
                try Resources.check(table, handle, system: UInt64(CROI_RSRC_SYSTEM_INFO_BASE))
                return KernelMemory.stats()
            }
        case UInt64(CROI_INFO_BTI):
            try answer(a[2], a[3]) { () throws(Status) -> croi_info_bti_t in
                let bti = try table.get(handle, type: .bti, rights: .inspect)
                return Dma.info(bti.object)
            }
        case UInt64(CROI_INFO_BTI_PROPERTIES):
            try answer(a[2], a[3]) { () throws(Status) -> croi_bti_properties_t in
                let bti = try table.get(handle, type: .bti, rights: .inspect)
                return Dma.properties(bti.object)
            }
        case UInt64(CROI_INFO_MSI):
            try answer(a[2], a[3]) { () throws(Status) -> croi_info_msi_t in
                let msi = try table.get(handle, type: .msi, rights: .inspect)
                return Msis.info(msi.object)
            }
        case UInt64(CROI_INFO_THREAD_TRACE):  // K10d
            try answer(a[2], a[3]) { () throws(Status) -> croi_info_thread_trace_t in
                let thread = try table.get(handle, type: .thread, rights: .inspect)
                return croi_info_thread_trace_t(trace_id: Processes.traceId(thread.object), reserved: 0)
            }
        case UInt64(CROI_INFO_VMAR_JIT):  // K15b
            try answer(a[2], a[3]) { () throws(Status) -> croi_info_vmar_jit_t in
                let vmar = try table.get(handle, type: .vmar, rights: .inspect)
                let v = VmarPointer(object: vmar.object).info
                let kind = try vmStatus { () throws(VmError) -> (reservation: Bool, jit: Bool, key: UInt8) in
                    try UserAspace.withView(v.aspace) { (aspace: borrowing UserAspace) throws(VmError) -> (reservation: Bool, jit: Bool, key: UInt8) in
                        try aspace.regionKind(v.region)
                    }
                }
                var info = croi_info_vmar_jit_t()
                info.flags = (kind.reservation ? UInt32(CROI_VMAR_JIT_FLAG_RESERVATION) : 0)
                    | (kind.jit ? UInt32(CROI_VMAR_JIT_FLAG_JIT) : 0)
                info.mechanism = !kind.reservation ? UInt32(CROI_JIT_MECHANISM_NONE)
                    : kind.key != 0 ? UInt32(CROI_JIT_MECHANISM_PROTECTION_KEYS) : UInt32(CROI_JIT_MECHANISM_VIEWS)
                info.key = UInt32(kind.key)
                return info
            }
        case UInt64(CROI_INFO_MEMORY_ACCOUNT):  // K15a
            try answer(a[2], a[3]) { () throws(Status) -> croi_info_memory_account_t in
                let account = try table.get(handle, type: .memoryAccount, rights: .inspect)
                return Accounts.info(account.object)
            }
        case UInt64(CROI_INFO_DEBUGLOG):  // K10d
            try answer(a[2], a[3]) { () throws(Status) -> croi_info_debuglog_t in
                _ = try table.get(handle, type: .log)
                return DebugLog.progress
            }
        case UInt64(CROI_INFO_RESOURCE):
            try answer(a[2], a[3]) { () throws(Status) -> croi_info_resource_t in
                let resource = try table.get(handle, type: .resource, rights: .inspect)
                return Resources.info(resource.object)
            }
        case UInt64(CROI_INFO_HANDLE_COUNT):  // K13a, Zircon's: INSPECT
            try answer(a[2], a[3]) { () throws(Status) -> croi_info_handle_count_t in
                let object = try table.get(handle, rights: .inspect)
                return croi_info_handle_count_t(handle_count: object.object.header.handleCount.load(ordering: .relaxed))
            }
        case UInt64(CROI_INFO_HANDLE_BASIC):
            try answer(a[2], a[3]) { () throws(Status) -> croi_info_handle_basic_t in
                var rights = Rights()
                let object = try table.get(handle, have: &rights)
                return croi_info_handle_basic_t(koid: object.koid, rights: rights.rawValue, type: object.type.rawValue,
                                                related_koid: Channels.relatedKoid(object.object), reserved: (0, 0))
            }
        default:
            throw .notSupported
        }
    }

    /// Handles `a[1]` if it is one of these topics; false if it isn't.
    static func taskInfo(_ a: InlineArray<6, UInt64>, _ table: borrowing HandleTable) throws(Status) -> Bool {
        let handle = UInt32(truncatingIfNeeded: a[0])
        guard a[1] >> 32 == 0 else { return false }
        let topic = UInt32(a[1]), version = topic >> 28
        switch topic & 0x0FFF_FFFF {  // the topic; versions differ in bits 31:28
        case 3 where version == 1:  // CROI_INFO_PROCESS
            let ref = try table.get(handle, type: .process, rights: .inspect)
            try single(processInfo(ref.object), a)
        case UInt32(CROI_INFO_THREAD) where version == 0:
            let ref = try table.get(handle, type: .thread, rights: .inspect)
            try single(threadInfo(ref.object), a)
        case 11 where version == 1:  // CROI_INFO_THREAD_EXCEPTION_REPORT (K13g)
            let ref = try table.get(handle, type: .thread, rights: .inspect)
            let report = try ref.object.header.lock.withLock { () throws(Status) -> croi_exception_report_t in
                let t = ThreadObjectPointer(object: ref.object)
                guard t.pointee.inException else { throw .badState }
                return t.pointee.exceptionReport
            }
            try single(report, a)
        case UInt32(CROI_INFO_THREAD_STATS) where version == 0:
            let ref = try table.get(handle, type: .thread, rights: .inspect)
            try single(try threadStats(ref.object), a)
        case 30 where version == 1:  // CROI_INFO_TASK_RUNTIME
            let ref = try table.get(handle, rights: .inspect)
            let (cpu, queue) = try runtime(ref.object)
            let info = croi_info_task_runtime_t(cpu_time: Int64(bitPattern: cpu), queue_time: Int64(bitPattern: queue),
                                                page_fault_time: 0, lock_contention_time: 0)
            try single(info, a)
        case UInt32(CROI_INFO_JOB) where version == 0:
            let ref = try table.get(handle, type: .job, rights: .inspect)
            let job = JobPointer(object: ref.object)
            let (code, dead, debugged) = ref.object.header.lock.withLock {
                (job.pointee.returnCode, job.pointee.dead, Exceptions.debuggerAttachedLocked(ref.object))
            }
            try single(croi_info_job_t(return_code: code, exited: dead ? 1 : 0, kill_on_oom: 0, debugger_attached: debugged ? 1 : 0,
                                       padding: (0, 0, 0, 0, 0)), a)
        case UInt32(CROI_INFO_JOB_CHILDREN) where version == 0, UInt32(CROI_INFO_JOB_PROCESSES) where version == 0:
            let ref = try table.get(handle, type: .job, rights: .enumerate)
            let wanted: ObjectType = a[1] == UInt64(CROI_INFO_JOB_CHILDREN) ? .job : .process
            var koids = UniqueArray<UInt64>()
            ref.object.header.lock.withLock {
                let job = JobPointer(object: ref.object)
                for i in 0..<job.pointee.children.count {
                    let child = ObjectPointer(address: job.pointee.children[i])
                    if child.header.type == wanted { koids.append(child.header.koid) }
                }
            }
            try list(koids.count, 8, a) { (i, address) throws(Status) in try put(koids[i], address) }
        case UInt32(CROI_INFO_PROCESS_THREADS) where version == 0:
            let ref = try table.get(handle, type: .process, rights: .enumerate)
            var koids = UniqueArray<UInt64>()
            ref.object.header.lock.withLock {
                let process = ProcessPointer(object: ref.object)
                for i in 0..<process.pointee.threads.count {
                    koids.append(ObjectPointer(address: process.pointee.threads[i]).header.koid)
                }
            }
            try list(koids.count, 8, a) { (i, address) throws(Status) in try put(koids[i], address) }
        case 23 where version == 3:  // CROI_INFO_VMO
            var rights = Rights()
            let ref = try table.get(handle, type: .vmo, have: &rights)  // no rights needed (Zircon's)
            let vmo = VmoPointer(object: ref.object)
            try single(vmoInfo(vmo, via: UInt32(CROI_INFO_VMO_VIA_HANDLE), rights: rights.rawValue), a)
        case 14 where version == 3:  // CROI_INFO_PROCESS_VMOS
            let ref = try table.get(handle, type: .process, rights: .inspect)
            var entries = try processVmos(ref.object)
            try list(entries.count, MemoryLayout<croi_info_vmo_t>.size, a) { (i, address) throws(Status) in
                try put(entries[i], address)
            }
            entries.removeAll()
        case 13 where version == 2:  // CROI_INFO_PROCESS_MAPS
            let ref = try table.get(handle, type: .process, rights: .inspect)
            let maps = try processMaps(ref.object)
            try list(maps.count, MemoryLayout<croi_info_maps_t>.size, a) { (i, address) throws(Status) in
                var entry = maps[i]  // a C union: not BitwiseCopyable to Swift
                let failed = withUnsafeBytes(of: &entry) {
                    unsafe UserCopy.to(address, $0.baseAddress!, UInt64($0.count))
                }
                guard failed == 0 else { throw .invalidArgs }
            }
        case UInt32(CROI_INFO_HANDLE_TABLE) where version == 0:
            let ref = try table.get(handle, type: .process, rights: .inspect | .manageProcess | .manageThread)
            let process = ProcessPointer(object: ref.object)
            var entries = UniqueArray<HandleTable.Entry>()
            ref.object.header.lock.withLock {
                if let address = process.pointee.handles?.address { HandleTable.snapshot(address: address, into: &entries) }
            }
            defer { for i in 0..<entries.count { ObjectPointer(address: entries[i].object).release() } }
            var infos = UniqueArray<croi_info_handle_extended_t>()
            for i in 0..<entries.count {
                let object = ObjectPointer(address: entries[i].object)
                infos.append(croi_info_handle_extended_t(
                    type: object.header.type.rawValue, handle_value: entries[i].value, rights: entries[i].rights.rawValue,
                    reserved: 0, koid: object.header.koid, related_koid: Channels.relatedKoid(object), peer_owner_koid: 0))
            }
            try list(infos.count, MemoryLayout<croi_info_handle_extended_t>.size, a) { (i, address) throws(Status) in
                try put(infos[i], address)
            }
            _ = entries.count
        default:
            return false
        }
        return true
    }

    // MARK: Writing

    private static func counts(_ actual: UInt64, _ avail: UInt64, _ a: InlineArray<6, UInt64>) throws(Status) {
        if a[4] != 0 { try put(actual, a[4]) }
        if a[5] != 0 { try put(avail, a[5]) }
    }

    /// A fixed-size record.
    private static func single<T: BitwiseCopyable>(_ value: T, _ a: InlineArray<6, UInt64>) throws(Status) {
        guard a[3] >= UInt64(MemoryLayout<T>.size) else {
            try counts(0, 1, a)
            throw .bufferTooSmall
        }
        try put(value, a[2])
        try counts(1, 1, a)
    }

    /// `count` records of `size` bytes: as many as fit.
    private static func list(_ count: Int, _ size: Int, _ a: InlineArray<6, UInt64>,
                             _ write: (Int, UInt64) throws(Status) -> Void) throws(Status) {
        let room = Int(min(a[3] / UInt64(size), UInt64(count)))
        for i in 0..<room { try write(i, a[2] + UInt64(i * size)) }
        try counts(UInt64(room), UInt64(count), a)
    }

    // MARK: Tasks

    private static func processInfo(_ object: ObjectPointer) -> croi_info_process_t {
        let process = ProcessPointer(object: object)
        return object.header.lock.withLock { () -> croi_info_process_t in
            var flags: UInt32 = 0
            switch process.pointee.state {
            case .initial: break
            case .running: flags = UInt32(CROI_INFO_PROCESS_FLAG_STARTED)
            case .dying, .dead: flags = UInt32(CROI_INFO_PROCESS_FLAG_STARTED) | UInt32(CROI_INFO_PROCESS_FLAG_EXITED)
            }
            if Exceptions.debuggerAttachedLocked(object) { flags |= UInt32(CROI_INFO_PROCESS_FLAG_DEBUGGER_ATTACHED) }
            return croi_info_process_t(return_code: process.pointee.returnCode,
                                       start_time: Int64(bitPattern: process.pointee.startTime), flags: flags,
                                       padding: (0, 0, 0, 0))
        }
    }

    private static func threadInfo(_ object: ObjectPointer) -> croi_info_thread_t {
        let thread = ThreadObjectPointer(object: object)
        return object.header.lock.withLock { () -> croi_info_thread_t in
            var info = croi_info_thread_t()
            info.wait_exception_channel_type = thread.pointee.exceptionChannelType
            switch thread.pointee.state {
            case .initial:
                info.state = UInt32(CROI_THREAD_STATE_NEW)
            case .dead:
                info.state = UInt32(CROI_THREAD_STATE_DEAD)
            case .running:
                guard thread.pointee.thread != 0 else {
                    info.state = UInt32(CROI_THREAD_STATE_NEW)  // started, not yet scheduled
                    return info
                }
                let scheduled = ThreadPointer(address: thread.pointee.thread)
                let (blocked, affinity) = Scheduler.locked { (scheduled.pointee.state == .blocked, scheduled.pointee.affinity) }
                info.cpu_affinity_mask.0 = affinity
                if thread.pointee.killed {
                    info.state = UInt32(CROI_THREAD_STATE_DYING)
                } else if thread.pointee.suspended {
                    info.state = UInt32(CROI_THREAD_STATE_SUSPENDED)
                } else if thread.pointee.exceptionFrame != 0 {
                    info.state = UInt32(CROI_THREAD_STATE_BLOCKED_EXCEPTION)
                } else if blocked {
                    info.state = blockedState(scheduled)
                } else {
                    info.state = UInt32(CROI_THREAD_STATE_RUNNING)
                }
            }
            return info
        }
    }

    /// Why a blocked user thread waits, from the syscall it is in (a page
    /// fault waits for a pager). Racy: a snapshot. Ports are the one wait
    /// (D23, D25): a sleep or a counter wait is a port_wait.
    private static func blockedState(_ thread: ThreadPointer) -> UInt32 {
        guard thread.pointee.enteredUser else { return UInt32(CROI_THREAD_STATE_BLOCKED) }  // parked before its first entry
        let user = unsafe UserTraps.userFrame(of: thread)
        guard unsafe ExceptionFrame.isSyscall(user.pointee) else { return UInt32(CROI_THREAD_STATE_BLOCKED_PAGER) }
        switch unsafe ExceptionFrame.syscallNumber(user.pointee) {
        case 90: return UInt32(CROI_THREAD_STATE_BLOCKED_FUTEX)
        case 33: return UInt32(CROI_THREAD_STATE_BLOCKED_PORT)
        case 83: return UInt32(CROI_THREAD_STATE_BLOCKED_CHANNEL)
        // The calls that commit a pager VMO's pages (or copy through them).
        case 45, 76, 104, 152, 230, 231, 233: return UInt32(CROI_THREAD_STATE_BLOCKED_PAGER)
        default: return UInt32(CROI_THREAD_STATE_BLOCKED)
        }
    }

    private static func threadStats(_ object: ObjectPointer) throws(Status) -> croi_info_thread_stats_t {
        let thread = ThreadObjectPointer(object: object)
        return try object.header.lock.withLock { () throws(Status) -> croi_info_thread_stats_t in
            guard thread.pointee.state != .dead else { throw .badState }  // Zircon's
            guard thread.pointee.thread != 0 else {
                return croi_info_thread_stats_t(total_runtime: 0, last_scheduled_cpu: UInt32(CROI_INFO_INVALID_CPU),
                                                padding: (0, 0, 0, 0))
            }
            let scheduled = ThreadPointer(address: thread.pointee.thread)
            let (cpu, _) = Scheduler.runtime(scheduled)
            let last = Scheduler.locked { scheduled.pointee.cpusSeen == 0 ? UInt32(CROI_INFO_INVALID_CPU) : UInt32(scheduled.pointee.cpu) }
            return croi_info_thread_stats_t(total_runtime: Int64(bitPattern: cpu), last_scheduled_cpu: last,
                                            padding: (0, 0, 0, 0))
        }
    }

    /// TASK_RUNTIME: a thread's own; a process's threads', dead and alive;
    /// a job's processes' and jobs', recursively.
    private static func runtime(_ object: ObjectPointer) throws(Status) -> (UInt64, UInt64) {
        switch object.header.type {
        case .thread:
            let thread = ThreadObjectPointer(object: object)
            return object.header.lock.withLock { () -> (UInt64, UInt64) in
                if thread.pointee.thread != 0 { return Scheduler.runtime(ThreadPointer(address: thread.pointee.thread)) }
                return (thread.pointee.finalCpuTime, thread.pointee.finalQueueTime)
            }
        case .process:
            let process = ProcessPointer(object: object)
            var threads = UniqueArray<UInt64>()
            var total = object.header.lock.withLock { () -> (UInt64, UInt64) in
                for i in 0..<process.pointee.threads.count {
                    let t = ObjectPointer(address: process.pointee.threads[i])
                    if t.tryRetain() { threads.append(t.address) }
                }
                return (process.pointee.deadCpu, process.pointee.deadQueue)
            }
            for i in 0..<threads.count {
                let t = ObjectPointer(address: threads[i])
                let live = t.header.lock.withLock { () -> (UInt64, UInt64)? in
                    let p = ThreadObjectPointer(object: t).pointee.thread
                    return p == 0 ? nil : Scheduler.runtime(ThreadPointer(address: p))
                }
                if let live { total = (total.0 &+ live.0, total.1 &+ live.1) }  // dead ones are in deadCpu
                t.release()
            }
            return total
        case .job:
            let job = JobPointer(object: object)
            var children = UniqueArray<UInt64>()
            var total = object.header.lock.withLock { () -> (UInt64, UInt64) in
                for i in 0..<job.pointee.children.count {
                    let c = ObjectPointer(address: job.pointee.children[i])
                    if c.tryRetain() { children.append(c.address) }
                }
                return (job.pointee.deadCpu, job.pointee.deadQueue)
            }
            for i in 0..<children.count {
                let child = ObjectPointer(address: children[i])
                if let more = try? runtime(child) { total = (total.0 &+ more.0, total.1 &+ more.1) }
                child.release()
            }
            return total
        default:
            throw .wrongType
        }
    }

    // MARK: VMOs and address spaces

    static func vmoInfo(_ vmo: VmoPointer, via: UInt32, rights: UInt32) -> croi_info_vmo_t {
        var info = croi_info_vmo_t()
        // K14g: an alias has nothing attributed (its pages are its root's,
        // Zircon's rule); a reference's size and pager are its root's.
        let alias = vmo.pointee.isAlias
        let (committed, spaces) = alias ? (0, 0) : vmo.attribution(offset: 0, size: vmo.pointee.size)
        let root = vmo.target.vmo
        let size = vmo.sizeOwner.pointee.size
        vmo.pointee.lock.withLock {
            info.koid = vmo.pointee.koid
            let name = vmo.pointee.name
            withUnsafeMutableBytes(of: &info.name) { bytes in
                for i in 0..<32 { unsafe bytes[i] = name[i] }
            }
            info.size_bytes = size
            info.parent_koid = (vmo.pointee.owner ?? vmo.pointee.parent).map { $0.pointee.koid } ?? 0
            info.num_children = UInt64(vmo.pointee.children)
            info.num_mappings = UInt64(vmo.pointee.mappers.count)
            var flags = via
            switch vmo.pointee.kind {
            case .anonymous:
                flags |= UInt32(CROI_INFO_VMO_TYPE_PAGED)
                if vmo.pointee.resizable { flags |= UInt32(CROI_INFO_VMO_RESIZABLE) }
                if root.pointee.pager != nil { flags |= UInt32(CROI_INFO_VMO_PAGER_BACKED) }
                if vmo.pointee.discardable { flags |= UInt32(CROI_INFO_VMO_DISCARDABLE) }
                if vmo.pointee.clone { flags |= UInt32(CROI_INFO_VMO_IS_COW_CLONE) }
            case .contiguous:
                flags |= UInt32(CROI_INFO_VMO_TYPE_PAGED) | UInt32(CROI_INFO_VMO_CONTIGUOUS)
            case .physical:
                break
            }
            info.flags = flags
            info.committed_change_events = vmo.pointee.reclamationEvents  // K14a
            info.handle_rights = rights
            switch vmo.pointee.cache {
            case .cached: info.cache_policy = UInt32(CROI_CACHE_POLICY_CACHED)
            case .uncached: info.cache_policy = UInt32(CROI_CACHE_POLICY_UNCACHED)
            case .device: info.cache_policy = UInt32(CROI_CACHE_POLICY_UNCACHED_DEVICE)
            case .writeCombining: info.cache_policy = UInt32(CROI_CACHE_POLICY_WRITE_COMBINING)
            }
        }
        info.share_count = spaces
        info.committed_bytes = committed
        info.populated_bytes = committed
        if spaces <= 1 {
            info.committed_private_bytes = committed
            info.populated_private_bytes = committed
        }
        info.committed_scaled_bytes = committed / max(spaces, 1)
        info.populated_scaled_bytes = info.committed_scaled_bytes
        return info
    }

    /// PROCESS_VMOS: its VMO handles, then every mapping (BAD_STATE unless
    /// it is running, Zircon's).
    private static func processVmos(_ object: ObjectPointer) throws(Status) -> UniqueArray<croi_info_vmo_t> {
        let process = ProcessPointer(object: object)
        var handles = UniqueArray<HandleTable.Entry>()
        try object.header.lock.withLock { () throws(Status) in
            guard process.pointee.state == .running else { throw .badState }
            if let address = process.pointee.handles?.address { HandleTable.snapshot(address: address, into: &handles) }
        }
        var infos = UniqueArray<croi_info_vmo_t>()
        for i in 0..<handles.count {
            let entry = ObjectPointer(address: handles[i].object)
            if entry.header.type == ObjectType.vmo {
                infos.append(vmoInfo(VmoPointer(object: entry),
                                     via: UInt32(CROI_INFO_VMO_VIA_HANDLE), rights: handles[i].rights.rawValue))
            }
            entry.release()
        }
        handles.removeAll()
        let record = process.pointee.aspaceRecord
        var vmos = UniqueArray<UInt64>()
        record.pointee.lock.withLock {
            guard !record.pointee.dead else { return }
            for i in 0..<record.pointee.mappings.count {
                let vmo = record.pointee.mappings[i].holder  // K14g: the VMO mapped, an alias too
                vmo.retain()
                vmos.append(vmo.address)
            }
        }
        for i in 0..<vmos.count {
            let vmo = VmoPointer(address: vmos[i])
            infos.append(vmoInfo(vmo, via: UInt32(CROI_INFO_VMO_VIA_MAPPING), rights: 0))
            vmo.release()
        }
        return infos
    }

    /// PROCESS_MAPS: the address space (depth 0), then its regions and
    /// mappings depth first in address order.
    private static func processMaps(_ object: ObjectPointer) throws(Status) -> UniqueArray<croi_info_maps_t> {
        let record = ProcessPointer(object: object).pointee.aspaceRecord
        let koid = object.header.koid
        var out = UniqueArray<croi_info_maps_t>()
        try record.pointee.lock.withLock { () throws(Status) in
            guard !record.pointee.dead else { throw .badState }
            var aspace = croi_info_maps_t()
            setName(&aspace, "proc:", number: koid)
            aspace.base = UserLayout.base
            aspace.size = UserLayout.top - UserLayout.base
            aspace.type = UInt32(CROI_INFO_MAPS_TYPE_ASPACE)
            out.append(aspace)
            emit(record, &out)
        }
        return out
    }

    /// The root region, then every region and mapping under it, depth first
    /// in address order, in one pass with a stack of the open regions (a
    /// nest as deep as the caller made it costs heap, not kernel stack, and
    /// each region and mapping is visited once). `regions` and `mappings`
    /// are sorted by base; regions that share a base are one nest (a child
    /// at its parent's base), stored newest first, so each run is read
    /// backwards to put the parent before its child. Aspace lock held.
    private static func emit(_ record: UserAspacePointer, _ out: inout UniqueArray<croi_info_maps_t>) {
        func vmarEntry(_ id: UInt32, _ base: UInt64, _ size: UInt64, _ depth: UInt64) -> croi_info_maps_t {
            var vmar = croi_info_maps_t()
            setName(&vmar, id == UserAspace.root ? "root" : "useralloc", number: nil)
            vmar.base = base
            vmar.size = size
            vmar.depth = depth
            vmar.type = UInt32(CROI_INFO_MAPS_TYPE_VMAR)
            return vmar
        }
        out.append(vmarEntry(UserAspace.root, UserLayout.base, UserLayout.top - UserLayout.base, 1))
        var open = UniqueArray<UInt32>()  // the regions enclosing the next entry, outermost first
        open.append(UserAspace.root)
        let regions = record.pointee.regions.count, mappings = record.pointee.mappings.count
        var m = 0
        var runStart = 0, runEnd = 0, cur = -1  // regions [runStart, runEnd) share a base; `cur` counts down
        while true {
            if cur < runStart {  // the run is spent: the next
                runStart = runEnd
                if runStart < regions {
                    var end = runStart + 1
                    while end < regions, record.pointee.regions[end].base == record.pointee.regions[runStart].base {
                        end += 1
                    }
                    runEnd = end
                    cur = end - 1
                }
            }
            let haveRegion = cur >= runStart, haveMapping = m < mappings
            guard haveRegion || haveMapping else { return }
            if haveRegion, !haveMapping || record.pointee.regions[cur].base < record.pointee.mappings[m].base {
                let child = record.pointee.regions[cur]
                cur -= 1
                guard child.id != UserAspace.root else { continue }
                while open.count > 1, open[open.count - 1] != child.parent { _ = open.popLast() }
                out.append(vmarEntry(child.id, child.base, child.size, UInt64(open.count) + 1))
                open.append(child.id)
            } else {
                let mapping = record.pointee.mappings[m]
                m += 1
                while open.count > 1, open[open.count - 1] != mapping.region { _ = open.popLast() }
                out.append(mappingEntry(mapping, depth: UInt64(open.count) + 1))
            }
        }
    }

    private static func mappingEntry(_ mapping: Mapping, depth: UInt64) -> croi_info_maps_t {
        var entry = croi_info_maps_t()
        let name = mapping.holder.pointee.lock.withLock { mapping.holder.pointee.name }
        withUnsafeMutableBytes(of: &entry.name) { bytes in
            for i in 0..<32 { unsafe bytes[i] = name[i] }
        }
        entry.base = mapping.base
        entry.size = mapping.size
        entry.depth = depth
        entry.type = UInt32(CROI_INFO_MAPS_TYPE_MAPPING)
        var flags: UInt32 = 0
        if mapping.rights.contains(.read) { flags |= UInt32(CROI_VM_PERM_READ) }
        if mapping.rights.contains(.write) { flags |= UInt32(CROI_VM_PERM_WRITE) }
        if mapping.rights.contains(.execute) { flags |= UInt32(CROI_VM_PERM_EXECUTE) }
        if mapping.rights.contains(.guarded) { flags |= UInt32(CROI_VM_PERM_GUARDED) }
        // An alias (K14g) has nothing attributed: its pages are its root's.
        let (committed, spaces) = mapping.holder == mapping.vmo
            ? mapping.vmo.attribution(offset: mapping.offset, size: mapping.size) : (0, 1)
        var m = croi_info_maps_mapping_t()
        m.mmu_flags = flags
        m.vmo_koid = mapping.holder.pointee.koid
        m.vmo_offset = mapping.holderOffset
        m.committed_bytes = committed
        m.populated_bytes = committed
        if spaces <= 1 {
            m.committed_private_bytes = committed
            m.populated_private_bytes = committed
        }
        m.committed_scaled_bytes = committed / max(spaces, 1)
        m.populated_scaled_bytes = m.committed_scaled_bytes
        unsafe entry.u.mapping = m  // a C union
        return entry
    }

    private static func setName(_ entry: inout croi_info_maps_t, _ text: StaticString, number: UInt64?) {
        withUnsafeMutableBytes(of: &entry.name) { bytes in
            var at = 0
            for i in 0..<text.utf8CodeUnitCount where at < 31 {
                unsafe bytes[at] = text.utf8Start[i]
                at += 1
            }
            if let number {
                var digits = InlineArray<20, UInt8>(repeating: 0)
                var n = number, count = 0
                repeat {
                    digits[count] = UInt8(48 + n % 10)
                    n /= 10
                    count += 1
                } while n > 0
                while count > 0, at < 31 {
                    count -= 1
                    unsafe bytes[at] = digits[count]
                    at += 1
                }
            }
        }
    }
}
