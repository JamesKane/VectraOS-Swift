import CroiRuntime
import Synchronization

// LibcSuite.c: what only C can do (variadic calls, `_Thread_local`).
@_extern(c, "libc_suite_format") func libcSuiteFormat(_ buffer: UnsafeMutablePointer<CChar>, _ size: Int) -> Int32
@_extern(c, "libc_suite_truncated") func libcSuiteTruncated(_ buffer: UnsafeMutablePointer<CChar>, _ size: Int) -> Int32
@_extern(c, "libc_suite_long_double") func libcSuiteLongDouble(_ buffer: UnsafeMutablePointer<CChar>, _ size: Int)
    -> Int32
@_extern(c, "libc_suite_tls_image") func libcSuiteTlsImage() -> Int32
@_extern(c, "libc_suite_mappings") func libcSuiteMappings() -> Int32
@_extern(c, "libc_suite_wait_hints") func libcSuiteWaitHints() -> Int32
@_extern(c, "libc_suite_affinity") func libcSuiteAffinity() -> Int32
@_extern(c, "td_thread_set_cpus") func threadSetCpus(_ thread: UInt32, _ mask: UInt64) -> Int32
@_extern(c, "libc_suite_tls_mark") func libcSuiteTlsMark()
@_extern(c, "libc_suite_tls_marked") func libcSuiteTlsMarked() -> Int32
// LibcSuiteText.c's checks.
@_extern(c, "libc_suite_locale") func libcSuiteLocale() -> Int32
@_extern(c, "libc_suite_scan") func libcSuiteScan() -> Int32
@_extern(c, "libc_suite_asprintf") func libcSuiteAsprintf() -> Int32
@_extern(c, "libc_suite_strftime") func libcSuiteStrftime() -> Int32
@_extern(c, "libc_suite_setjmp") func libcSuiteSetjmp() -> Int32
@_extern(c, "libc_suite_getopt") func libcSuiteGetopt() -> Int32
@_extern(c, "libc_suite_usage") func libcSuiteUsage() -> Int32
@_extern(c, "libc_suite_no_files") func libcSuiteNoFiles() -> Int32
// The dispatch table (native/dispatch.c, D128).
@_extern(c, "td_libc_dispatch_protected") func libcDispatchProtected() -> Int32
@_extern(c, "td_memcpy_baseline") func memcpyBaseline(_ d: UnsafeMutableRawPointer, _ s: UnsafeRawPointer, _ n: Int)
    -> UnsafeMutableRawPointer
@_extern(c, "td_memmove_baseline") func memmoveBaseline(_ d: UnsafeMutableRawPointer, _ s: UnsafeRawPointer, _ n: Int)
    -> UnsafeMutableRawPointer
@_extern(c, "td_memset_baseline") func memsetBaseline(_ s: UnsafeMutableRawPointer, _ c: Int32, _ n: Int)
    -> UnsafeMutableRawPointer
@_extern(c, "libc_suite_tls_thread") func libcSuiteTlsThread(_ arg: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?

/// The libc natively (system/libc, V2): its functions under their C
/// names, as C and the toolchains' runtimes call them; printf's family and
/// long double through C (LibcSuite.c); its pthreads over the floor's
/// threads and futexes (after todhchai's pthread-test.c); and ELF TLS.
/// Correctness, function by function, is the hosted LibCTests' and
/// PThreadTests' (compared with glibc's); this checks the native build:
/// the exports, the C ABI, each arch's long double, threads and TLS.
enum LibcSuite {
    static func run() {
        strings()
        dispatch()
        conversions()
        formatting()
        threads()
        locks()
        keysAndExits()
        timeouts()
        tls()
        check(libcSuiteMappings() != 0, "mmap, munmap and mprotect: anonymous mappings, and what they refuse")
        check(libcSuiteWaitHints() != 0, "sev and wfe run in user mode: Swift's Mutex spins with wfe")
        check(libcSuiteAffinity() != 0, "sched_setaffinity and pthread_setaffinity_np keep the thread to its CPUs")
        deadlineAffinity()
        text()
        print("swift: libc passed")
    }

    /// A thread with a deadline, admitted on CPU 0: a mask without that CPU
    /// is refused and changes nothing, one with it is taken, and once the
    /// deadline is gone any is.
    static func deadlineAffinity() {
        let root = td_startup_peek(croi_pa_hnd(UInt32(CROI_PA_RESOURCE), 0))
        let me = td_runtime_thread_self
        func apply(_ flags: UInt32, mask: UInt64, _ refusal: inout UInt32) -> Int64 {
            var info = croi_profile_info_t()
            info.flags = flags
            if flags & UInt32(CROI_PROFILE_INFO_FLAG_DEADLINE) != 0 {
                info.deadline_params = croi_sched_deadline_params_t(capacity: 1_000_000, relative_deadline: 10_000_000,
                                                                    period: 10_000_000)
            } else {
                info.priority = Int32(CROI_PRIORITY_DEFAULT)
            }
            info.cpu_mask.0 = mask
            var out: UInt32 = 0
            check(Sys.call(CROI_SYS_PROFILE_CREATE, UInt64(root), 0, Sys.address(&info), Sys.address(&out)), is: 0,
                  "creating a profile")
            let profile = Handle(adopting: out)
            return Sys.call(CROI_SYS_OBJECT_SET_PROFILE, UInt64(me), profile.arg, 0, Sys.address(&refusal))
        }
        let maskOnly = UInt32(CROI_PROFILE_INFO_FLAG_CPU_MASK)
        var refusal: UInt32 = 0
        check(apply(UInt32(CROI_PROFILE_INFO_FLAG_DEADLINE) | maskOnly, mask: 1, &refusal), is: 0, "a deadline on CPU 0")
        check(apply(maskOnly, mask: 0b10, &refusal), is: Status.noResources, "a mask without the admitted CPU refused")
        check(refusal == UInt32(CROI_ADMISSION_NO_ELIGIBLE_CPU), "and why")
        check(threadSetCpus(me, 0b10) == 16, "EBUSY from the libc's")
        check(apply(maskOnly, mask: 0b11, &refusal), is: 0, "a mask with it taken")
        check(refusal == UInt32(CROI_ADMISSION_ACCEPTED), "and no reason")
        check(apply(UInt32(CROI_PROFILE_INFO_FLAG_PRIORITY), mask: 0, &refusal), is: 0, "the deadline gone")
        check(threadSetCpus(me, 0b10) == 0, "then any mask")
        check(threadSetCpus(me, .max) == 0, "and every CPU again")
    }

    /// What C++'s iostreams and ported C programs take from the libc
    /// (LibcSuiteText.c): the C locale, sscanf, asprintf, strftime,
    /// setjmp, getopt_long, getrusage and rand, and file streams with no
    /// fdio to open files (fdio-test has them with one).
    static func text() {
        check(libcSuiteLocale() != 0, "the C locale: setlocale, localeconv, locale objects, the *_l forms, collation")
        check(libcSuiteScan() != 0, "sscanf: each conversion, width and length, its failures and EOF")
        check(libcSuiteAsprintf() != 0, "asprintf")
        check(libcSuiteStrftime() != 0, "strftime: every conversion, ISO weeks, a zone, a full buffer")
        check(libcSuiteSetjmp() != 0, "setjmp and longjmp through frames")
        check(libcSuiteGetopt() != 0, "getopt_long: short, long, prefixes, flags, unknowns, --")
        check(libcSuiteUsage() != 0, "getrusage's CPU time grows; gettimeofday; rand repeats for a seed")
        check(libcSuiteNoFiles() != 0, "file streams and the *at calls with no fdio: ENOENT, ESPIPE, ENOSYS")
    }

    /// A C string's bytes equal `text`'s.
    static func same(_ c: UnsafePointer<CChar>, _ text: StaticString) -> Bool {
        guard unsafe strlen(c) == text.utf8CodeUnitCount else { return false }
        return unsafe memcmp(c, text.utf8Start, text.utf8CodeUnitCount) == 0
    }

    static func cString(_ text: StaticString) -> UnsafePointer<CChar> {
        unsafe UnsafeRawPointer(text.utf8Start).assumingMemoryBound(to: CChar.self)
    }

    /// memcpy, memmove and memset through the dispatch table: its page read
    /// only once the floor selected it, and each routine the CPU's tier
    /// chose, and the baseline's, agreeing with a byte at a time on every
    /// length to 300 and some to 700, at destinations across a 64-byte
    /// line, overlapping both ways (by less than a vector and by more) for
    /// memmove.
    static func dispatch() {
        check(libcDispatchProtected() == 0, "the dispatch table is read only")
        let size = 2048
        let a = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 64)
        let b = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 64)
        let r = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 64)
        defer {
            unsafe a.deallocate()
            unsafe b.deallocate()
            unsafe r.deallocate()
        }
        // A byte at a time, back to front when the destination is above.
        func move(_ d: Int, _ s: Int, _ n: Int) {
            for k in 0..<n {
                let i = d > s ? n - 1 - k : k
                unsafe r.storeBytes(of: r.load(fromByteOffset: s + i, as: UInt8.self), toByteOffset: d + i, as: UInt8.self)
            }
        }
        func set(_ d: Int, _ n: Int) {
            for i in 0..<n { unsafe r.storeBytes(of: UInt8(truncatingIfNeeded: n), toByteOffset: d + i, as: UInt8.self) }
        }
        func fill(_ p: UnsafeMutableRawPointer, _ seed: Int) {
            for i in 0..<size / 8 {
                unsafe p.storeBytes(of: UInt64(i) &* 0x9E37_79B9_7F4A_7C15 &+ UInt64(seed), toByteOffset: i * 8, as: UInt64.self)
            }
        }
        func same() -> Bool { unsafe memcmp(a, r, size) == 0 && memcmp(b, r, size) == 0 }
        func fillAll(_ seed: Int) {
            unsafe fill(a, seed)
            unsafe fill(b, seed)
            unsafe fill(r, seed)
        }
        var copies = true, moves = true, sets = true
        var n = 0
        while n <= 700 {
            defer { n += n < 300 ? 1 : 13 }
            for offset in [0, 1, 7, 8, 31, 33, 57, 63] as InlineArray<8, Int> {
                let src = 1024 + (n % 3)
                fillAll(n)
                _ = unsafe memcpy(a + offset, a + src, n)
                _ = unsafe memcpyBaseline(b + offset, b + src, n)
                move(offset, src, n)
                if !same() { copies = false }
                // Overlapping, the destination above the source and below it.
                for shift in [-65, -5, 3, 17, 64, 100] as InlineArray<6, Int> {
                    fillAll(n)
                    _ = unsafe memmove(a + 200 + offset + shift, a + 200, n)
                    _ = unsafe memmoveBaseline(b + 200 + offset + shift, b + 200, n)
                    move(200 + offset + shift, 200, n)
                    if !same() { moves = false }
                }
                fillAll(n)
                _ = unsafe memset(a + offset, Int32(n), n)
                _ = unsafe memsetBaseline(b + offset, Int32(n), n)
                set(offset, n)
                if !same() { sets = false }
            }
        }
        check(copies, "memcpy and the baseline's agree with a byte at a time")
        check(moves, "memmove and the baseline's agree with a byte at a time, overlapping")
        check(sets, "memset and the baseline's agree with a byte at a time")
    }

    static func strings() {
        check(unsafe strlen(cString("croi\0")) == 4, "strlen")
        check(unsafe strcmp(cString("abc\0"), cString("abd\0")) < 0, "strcmp")
        check(unsafe strncasecmp(cString("VECTRA\0"), cString("vectraos\0"), 6) == 0, "strncasecmp")
        check(unsafe strchr(cString("a/b/c\0"), 0x2F) == cString("a/b/c\0") + 1, "strchr")
        let b = unsafe UnsafeMutablePointer<CChar>.allocate(capacity: 64)
        defer { unsafe b.deallocate() }
        _ = unsafe memset(b, 0x55, 64)
        _ = unsafe memset(b, 0, 64)
        var zeroed = true
        for i in 0..<64 where unsafe b[i] != 0 { zeroed = false }
        check(zeroed, "memset")
        _ = unsafe memcpy(b, cString("overlap\0"), 8)
        _ = unsafe memmove(b + 2, b, 8)
        check(unsafe same(b, "ovoverlap"), "memmove overlapping")
        check(unsafe strerror_r(EINVAL, b, 64) == 0 && b[0] != 0, "strerror_r")
        check(isalpha(0x41) != 0 && isdigit(0x41) == 0 && toupper(0x61) == 0x41, "ctype")
    }

    static func conversions() {
        var end: UnsafeMutablePointer<CChar>? = nil
        let text = unsafe cString("  -0x7fz\0")
        check(unsafe strtol(text, &end, 0) == -127 && end == UnsafeMutablePointer(mutating: text) + 7,
              "strtol: base from the prefix, the end")
        check(unsafe strtoull(cString("0b1011\0"), nil, 0) == 11, "strtoull: C23's 0b")
        check(unsafe strtod(cString("0x1.8p1\0"), nil) == 3, "strtod: hex")
        check(unsafe strtod(cString("1e400\0"), nil) == .infinity, "strtod: overflow")
        check(unsafe strtod(cString("0.1\0"), nil) == 0.1, "strtod: correctly rounded")
        check(sqrt(2.0) * sqrt(2.0) - 2 < 1e-15 && floor(-1.5) == -2 && fmod(7, 3) == 1, "libm")
        let values = unsafe UnsafeMutablePointer<Int32>.allocate(capacity: 6)
        defer { unsafe values.deallocate() }
        let unsorted: InlineArray<6, Int32> = [5, -3, 9, 0, 2, -8]
        for i in 0..<6 { unsafe values[i] = unsorted[i] }
        unsafe qsort(values, 6, 4) { a, b in
            let x = unsafe a!.load(as: Int32.self), y = unsafe b!.load(as: Int32.self)
            return x < y ? -1 : x > y ? 1 : 0
        }
        check(unsafe values[0] == -8 && values[1] == -3 && values[5] == 9, "qsort")
    }

    static func formatting() {
        let b = unsafe UnsafeMutablePointer<CChar>.allocate(capacity: 64)
        defer { unsafe b.deallocate() }
        let n = unsafe libcSuiteFormat(b, 64)
        check(unsafe Int(n) == strlen(b) && same(b, "-42|   ab|ff  |3.142|1.000000e-300|z|-9007199254740993|%"),
              "snprintf: integers, strings, widths, floats, %%")
        check(unsafe libcSuiteTruncated(b, 6) == 15 && same(b, "trunc"), "snprintf: truncated, the length it wanted")
        _ = unsafe libcSuiteLongDouble(b, 64)
        #if arch(x86_64)
        check(unsafe same(b, "0.1000000000000000000013553"), "long double: x87's")
        #else
        check(unsafe same(b, "0.1"), "long double: binary128's")
        #endif
    }

    typealias Body = @convention(c) (UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?

    /// Starts `n` threads running `body`, then joins them.
    static func spawn(_ n: Int, _ body: Body) {
        var threads = InlineArray<8, pthread_t>(repeating: 0)
        for i in 0..<n { check(unsafe pthread_create(&threads[i], nil, body, nil) == 0, "pthread_create") }
        for i in 0..<n { check(unsafe pthread_join(threads[i], nil) == 0, "pthread_join") }
    }

    /// Results through join, and a contended mutex.
    static func threads() {
        var threads = InlineArray<8, pthread_t>(repeating: 0)
        for i in 0..<8 {
            check(unsafe pthread_create(&threads[i], nil, { arg in unsafe arg! + 1 },
                                        UnsafeMutableRawPointer(bitPattern: (i + 1) * 16)) == 0, "pthread_create")
        }
        for i in 0..<8 {
            var result: UnsafeMutableRawPointer? = nil
            check(unsafe pthread_join(threads[i], &result) == 0 && result == UnsafeMutableRawPointer(bitPattern: (i + 1) * 16 + 1),
                  "join's result")
        }
        check(pthread_join(pthread_self(), nil) == EDEADLK, "joining oneself")
        unsafe spawn(8) { _ in
            for _ in 0..<20000 {
                unsafe pthread_mutex_lock(&shared.pointee.mutex)
                unsafe shared.pointee.counter += 1
                unsafe pthread_mutex_unlock(&shared.pointee.mutex)
            }
            return nil
        }
        check(unsafe shared.pointee.counter == 160_000, "a mutex's counter")
    }

    /// A condition handing items over, a read-write lock, once.
    static func locks() {
        var producers = InlineArray<4, pthread_t>(repeating: 0), consumers = InlineArray<4, pthread_t>(repeating: 0)
        for i in 0..<4 {
            _ = unsafe pthread_create(&producers[i], nil, { _ in
                for _ in 0..<items {
                    unsafe pthread_mutex_lock(&shared.pointee.mutex)
                    unsafe shared.pointee.queue += 1
                    unsafe pthread_cond_signal(&shared.pointee.cond)
                    unsafe pthread_mutex_unlock(&shared.pointee.mutex)
                }
                return nil
            }, nil)
            _ = unsafe pthread_create(&consumers[i], nil, { _ in
                for _ in 0..<items {
                    unsafe pthread_mutex_lock(&shared.pointee.mutex)
                    while unsafe shared.pointee.queue == 0 {
                        unsafe pthread_cond_wait(&shared.pointee.cond, &shared.pointee.mutex)
                    }
                    unsafe shared.pointee.queue -= 1
                    unsafe shared.pointee.taken += 1
                    unsafe pthread_mutex_unlock(&shared.pointee.mutex)
                }
                return nil
            }, nil)
        }
        for i in 0..<4 {
            _ = pthread_join(producers[i], nil)
            _ = pthread_join(consumers[i], nil)
        }
        check(unsafe shared.pointee.taken == 4 * items && shared.pointee.queue == 0, "a condition's items")

        unsafe spawn(8) { _ in
            for i in 0..<2000 {
                if i % 4 == 0 {
                    unsafe pthread_rwlock_wrlock(&shared.pointee.rwlock)
                    unsafe shared.pointee.writers += 1
                    if unsafe shared.pointee.writers != 1 || readers.load(ordering: .sequentiallyConsistent) != 0 {
                        bad.add(1, ordering: .relaxed)
                    }
                    unsafe shared.pointee.writers -= 1
                } else {
                    unsafe pthread_rwlock_rdlock(&shared.pointee.rwlock)
                    readers.add(1, ordering: .sequentiallyConsistent)
                    if unsafe shared.pointee.writers != 0 { bad.add(1, ordering: .relaxed) }
                    readers.subtract(1, ordering: .sequentiallyConsistent)
                }
                unsafe pthread_rwlock_unlock(&shared.pointee.rwlock)
            }
            return nil
        }
        check(bad.load(ordering: .relaxed) == 0, "a read-write lock")

        unsafe spawn(8) { _ in
            unsafe pthread_once(&shared.pointee.once) { onceRuns.add(1, ordering: .relaxed) }
            return nil
        }
        check(onceRuns.load(ordering: .relaxed) == 1, "once")
    }

    /// A key's destructor runs at pthread_exit, deep in a call, and at a
    /// detached thread's end.
    static func keysAndExits() {
        check(unsafe pthread_key_create(&shared.pointee.key) { value in
            if unsafe value != nil { destroyed.add(1, ordering: .relaxed) }
        } == 0, "a key")
        let exits: Body = { _ in
            unsafe pthread_setspecific(shared.pointee.key, UnsafeRawPointer(bitPattern: 1))
            deeper()
        }
        var thread: pthread_t = 0
        var result: UnsafeMutableRawPointer? = nil
        _ = unsafe pthread_create(&thread, nil, exits, nil)
        check(unsafe pthread_join(thread, &result) == 0 && result == UnsafeMutableRawPointer(bitPattern: 0x77)
                  && destroyed.load(ordering: .relaxed) == 1, "pthread_exit and a destructor")
        var attributes = pthread_attr_t()
        _ = unsafe pthread_attr_init(&attributes)
        _ = unsafe pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED)
        check(unsafe pthread_create(&thread, &attributes, exits, nil) == 0, "a detached thread")
        let deadline = td_monotonic() + 5_000_000_000
        while destroyed.load(ordering: .relaxed) < 2 && td_monotonic() < deadline { td_sleep(td_monotonic() + 1_000_000) }
        check(destroyed.load(ordering: .relaxed) == 2, "a detached thread's end")
    }


    /// An error-checking mutex refuses a relock; a timed wait times out;
    /// a held mutex refuses trylock.
    static func timeouts() {
        var mutexAttributes = pthread_mutexattr_t()
        _ = unsafe pthread_mutexattr_init(&mutexAttributes)
        _ = unsafe pthread_mutexattr_settype(&mutexAttributes, PTHREAD_MUTEX_ERRORCHECK)
        var mutex = pthread_mutex_t()
        _ = unsafe pthread_mutex_init(&mutex, &mutexAttributes)
        check(unsafe pthread_mutex_lock(&mutex) == 0, "lock")
        check(unsafe pthread_mutex_lock(&mutex) == EDEADLK, "an error-checking relock")
        var condAttributes = pthread_condattr_t()
        _ = unsafe pthread_condattr_init(&condAttributes)
        _ = unsafe pthread_condattr_setclock(&condAttributes, CLOCK_MONOTONIC)
        var cond = pthread_cond_t()
        _ = unsafe pthread_cond_init(&cond, &condAttributes)
        var past = timespec()  // long past
        check(unsafe pthread_cond_timedwait(&cond, &mutex, &past) == ETIMEDOUT, "a timed wait")
        check(unsafe pthread_mutex_unlock(&mutex) == 0, "the mutex back after a timed wait")
        var plain = pthread_mutex_t()
        _ = unsafe pthread_mutex_lock(&plain)
        var other: pthread_t = 0
        var result: UnsafeMutableRawPointer? = nil
        _ = unsafe pthread_create(&other, nil, { arg in
            unsafe UnsafeMutableRawPointer(bitPattern: Int(pthread_mutex_trylock(arg!.assumingMemoryBound(to: pthread_mutex_t.self))))
        }, &plain)
        _ = unsafe pthread_join(other, &result)
        check(unsafe result == UnsafeMutableRawPointer(bitPattern: Int(EBUSY)), "trylock of a held mutex")
        _ = unsafe pthread_mutex_unlock(&plain)
    }

    /// ELF TLS through C: each thread starts with the program's image and
    /// keeps its own (errno included); the main thread's is untouched.
    static func tls() {
        check(unsafe libcSuiteTlsImage() != 0, "the main thread's TLS image")
        unsafe libcSuiteTlsMark()
        var threads = InlineArray<8, pthread_t>(repeating: 0)
        for i in 0..<8 {
            _ = unsafe pthread_create(&threads[i], nil, { arg in unsafe libcSuiteTlsThread(arg) },
                                      UnsafeMutableRawPointer(bitPattern: i + 10))
        }
        for i in 0..<8 {
            var ok: UnsafeMutableRawPointer? = nil
            _ = unsafe pthread_join(threads[i], &ok)
            check(unsafe ok != nil, "a thread's own TLS")
        }
        check(unsafe libcSuiteTlsMarked() != 0, "the main thread's TLS, after")
    }
}

// The threads' shared state, at file scope: a C function pointer can't
// capture, and a closure in a static method that names a static member
// captures the type.
private struct Shared {
    var mutex = pthread_mutex_t()
    var cond = pthread_cond_t()
    var rwlock = pthread_rwlock_t()
    var once = pthread_once_t()
    var key = pthread_key_t()
    var counter = 0
    var queue = 0
    var taken = 0
    var writers = 0
}
nonisolated(unsafe) private let shared: UnsafeMutablePointer<Shared> = {
    let p = unsafe UnsafeMutablePointer<Shared>.allocate(capacity: 1)
    unsafe p.initialize(to: Shared())
    return unsafe p
}()
private let readers = Atomic<Int>(0)
private let bad = Atomic<Int>(0)
private let onceRuns = Atomic<Int>(0)
private let destroyed = Atomic<Int>(0)
private let items = 4000

private func deeper() -> Never { unsafe pthread_exit(UnsafeMutableRawPointer(bitPattern: 0x77)) }
