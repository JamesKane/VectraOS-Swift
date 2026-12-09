import CroiRuntime

/// bin/icount: the kernel's instructions per operation, for `vx icount`.
/// Each workload is one system call (or a handful) in a loop, run five times,
/// with a mark (mark.c) just outside the loop on each side. The QEMU plugin
/// reports the instructions counted at each mark, so the bench itself prints
/// no time and no count: only what the plugin's lines belong to,
///
///   ICOUNT begin
///   ICOUNT <id> <rep> <n>      one per repetition, after the id's last one
///   ICOUNT FAIL <id> <step> <value>
///   ICOUNT end
///
/// Each workload is checked once for a correct result before it is timed.
/// The user-space loop is the same on every kernel; the kernel's share of
/// the count is what a change to the kernel moves.
@main
struct Icount {
    static let reps = 5
    /// A call number the kernel has no call for.
    static let unsupported: UInt64 = 0x3FFF

    @_extern(c, "icount_mark") static func mark()

    nonisolated(unsafe) static var items = UnsafeMutablePointer<croi_handle_duplicate_item_t>.allocate(capacity: 64)
    nonisolated(unsafe) static var closes = UnsafeMutablePointer<UInt32>.allocate(capacity: 64)
    nonisolated(unsafe) static var adds = UnsafeMutablePointer<croi_counter_add_item_t>.allocate(capacity: 64)
    nonisolated(unsafe) static var addCounters = UnsafeMutablePointer<UInt32>.allocate(capacity: 64)
    nonisolated(unsafe) static var basic = UnsafeMutablePointer<croi_info_handle_basic_t>.allocate(capacity: 1)
    nonisolated(unsafe) static var process: UInt32 = 0

    static func fail(_ id: String, _ step: Int, _ value: Int64) -> Never {
        print("ICOUNT FAIL \(id) \(step) \(value)")
        td_exit(1)
    }

    @inline(__always)
    static func address<T>(_ pointer: UnsafeMutablePointer<T>) -> UInt64 { UInt64(UInt(bitPattern: pointer)) }

    @inline(__always)
    static func sys(_ number: UInt64, _ a0: UInt64, _ a1: UInt64) -> Int64 {
        croi_syscall6(number, a0, a1, 0, 0, 0, 0)
    }

    /// `reps` repetitions of `n` runs of `body`, each between two marks; the
    /// repetitions are named after all are done, never between marks.
    @inline(__always)
    static func timed(_ id: String, _ n: Int, _ body: () -> Void) {
        for _ in 0..<reps {
            mark()
            var i = n
            while i != 0 {
                body()
                i &-= 1
            }
            mark()
        }
        for rep in 0..<reps { print("ICOUNT \(id) \(rep) \(n)") }
    }

    /// object_get_info of the process's own handle: a struct written to user memory.
    @inline(__always)
    static func info() -> Int64 {
        unsafe croi_syscall6(UInt64(CROI_SYS_OBJECT_GET_INFO), UInt64(process), UInt64(CROI_INFO_HANDLE_BASIC),
                      address(basic), UInt64(MemoryLayout<croi_info_handle_basic_t>.size), 0, 0)
    }

    /// Duplicates n handles in one call, then rebuilds the close list from the new handles.
    @inline(__always)
    static func duplicate(_ n: Int) -> Int64 {
        let items = unsafe items, closes = unsafe closes
        let done = unsafe sys(UInt64(CROI_SYS_HANDLE_DUPLICATE), address(items), UInt64(n))
        for i in 0..<n { unsafe closes[i] = unsafe items[i].out }
        return done
    }

    /// One op: duplicate n, close them in one call (batched) or n.
    @inline(__always)
    static func copyClose(_ n: Int, batched: Bool) -> Int64 {
        _ = duplicate(n)
        let closes = unsafe closes
        if batched { return unsafe sys(UInt64(CROI_SYS_HANDLE_CLOSE), address(closes), UInt64(n)) }
        var bad: Int64 = 0
        for i in 0..<n { bad |= unsafe sys(UInt64(CROI_SYS_HANDLE_CLOSE), address(closes + i), 1) }
        return bad
    }

    static func checkCopyClose(_ id: String, _ n: Int, batched: Bool, counter: UInt32) {
        let done = duplicate(n)
        if done != Int64(n) { fail(id, 1, done) }
        for i in 0..<n {
            let item = unsafe items[i]
            if item.status != 0 || item.out == 0 || item.out == counter { fail(id, 2, Int64(item.status)) }
        }
        if batched {
            let closed = unsafe sys(UInt64(CROI_SYS_HANDLE_CLOSE), address(closes), UInt64(n))
            if closed != 0 { fail(id, 3, closed) }
        } else {
            for i in 0..<n {
                let closed = unsafe sys(UInt64(CROI_SYS_HANDLE_CLOSE), address(closes + i), 1)
                if closed != 0 { fail(id, 3, closed) }
            }
        }
    }

    static func checkAdd(_ id: String, _ n: Int) {
        for i in 0..<n { unsafe adds[i].status = 1 }
        let done = unsafe sys(UInt64(CROI_SYS_COUNTER_ADD), address(adds), UInt64(n))
        if done != Int64(n) { fail(id, 1, done) }
        for i in 0..<n where unsafe adds[i].status != 0 { fail(id, 2, Int64(unsafe adds[i].status)) }
    }

    static func main() {
        print("ICOUNT begin")
        process = td_runtime_process_self
        if process == 0 { fail("setup", 1, 0) }
        var counter: UInt32 = 0
        var status = unsafe sys(UInt64(CROI_SYS_COUNTER_CREATE), 0, address(&counter))
        if status != 0 || counter == 0 { fail("setup", 2, status) }
        for i in 0..<64 {
            unsafe items[i] = croi_handle_duplicate_item_t(handle: counter, rights: UInt32(CROI_RIGHT_SAME_RIGHTS),
                                                           options: 0, out: 0, status: 0, reserved: 0)
        }

        // A1: the null call. A2: a number no call has (NOT_SUPPORTED).
        if sys(UInt64(CROI_SYS_NULL), 0, 0) != 0 { fail("A1", 1, 0) }
        timed("A1", 5000) { _ = sys(UInt64(CROI_SYS_NULL), 0, 0) }
        status = sys(unsupported, 0, 0)
        if status != Int64(CROI_ERR_NOT_SUPPORTED) { fail("A2", 1, status) }
        timed("A2", 5000) { _ = sys(unsupported, 0, 0) }

        // A3: object_get_info.
        status = info()
        if status != 0 { fail("A3", 1, status) }
        let koid = unsafe basic.pointee.koid, type = unsafe basic.pointee.type
        if type != UInt32(CROI_OBJ_TYPE_PROCESS) || koid == 0 {
            fail("A3", 2, 0)
        }
        timed("A3", 5000) { _ = info() }

        // A4, A10 to A13: duplicate n handles, close them in one call (batched) or n.
        checkCopyClose("A4", 1, batched: true, counter: counter)
        timed("A4", 2000) { _ = copyClose(1, batched: true) }
        checkCopyClose("A10", 8, batched: true, counter: counter)
        timed("A10", 500) { _ = copyClose(8, batched: true) }
        checkCopyClose("A11", 8, batched: false, counter: counter)
        timed("A11", 500) { _ = copyClose(8, batched: false) }
        checkCopyClose("A12", 64, batched: true, counter: counter)
        timed("A12", 50) { _ = copyClose(64, batched: true) }
        checkCopyClose("A13", 64, batched: false, counter: counter)
        timed("A13", 50) { _ = copyClose(64, batched: false) }

        // A5, A6: counter_add, one item and 64, on counters nothing is bound to.
        for i in 0..<64 {
            status = unsafe sys(UInt64(CROI_SYS_COUNTER_CREATE), 0, address(addCounters + i))
            if status != 0 { fail("A5", 0, status) }
            unsafe adds[i] = croi_counter_add_item_t(counter: unsafe addCounters[i], status: 1, amount: 1)
        }
        checkAdd("A5", 1)
        timed("A5", 5000) { _ = unsafe sys(UInt64(CROI_SYS_COUNTER_ADD), address(adds), 1) }
        checkAdd("A6", 64)
        timed("A6", 500) { _ = unsafe sys(UInt64(CROI_SYS_COUNTER_ADD), address(adds), 64) }

        print("ICOUNT end")
        td_exit(0)
    }
}
