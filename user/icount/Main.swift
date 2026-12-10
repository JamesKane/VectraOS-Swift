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
///
/// A9, A14 and A14r need a second process: `icount server`, this program
/// started again from bootfs (Spawn.swift) with its handles as PA_USER0
/// arguments. One server answers all three on one port, one binding each. The
/// plugin counts the whole CPU, so the server's user instructions are in those
/// rows' user figure.
@main
struct Icount {
    static let reps = 5
    /// A call number the kernel has no call for.
    static let unsupported: UInt64 = 0x3FFF

    @_extern(c, "icount_mark") static func mark()
    @_extern(c, "td_argv") static func arguments(_ count: UnsafeMutablePointer<Int32>?)
        -> UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?

    // The IPC workloads' shapes.
    enum Argument: UInt32 {
        case channel = 0  // A9: the server's end
        case request  // A14: the request counter (the server's doorbell)
        case reply  // A14: the reply counter (the client's)
        case ringVmo  // A14r: both rings
        case ringRequest  // A14r: the server's doorbell
        case ringReply  // A14r: the client's doorbell
        static let count = 6
    }
    /// The server's port keys, one per binding.
    static let keyChannel: UInt64 = 1
    static let keyRequest: UInt64 = 2
    static let keyRing: UInt64 = 3
    static let message = 16
    static let slotSize = 64
    static let ringSpan = 8192
    static let ringFormat: UInt64 = 0x4342  // "CB"
    static let forever = UInt64.max
    static let second: UInt64 = 1_000_000_000
    static let change = UInt32(CROI_BIND_CHANGE) | UInt32(CROI_BIND_PERSISTENT)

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

    // MARK: A9, A14, A14r: the server process

    static func bind(_ port: UInt32, _ handle: UInt32, _ options: UInt32, key: UInt64, trigger: UInt64 = 0) -> Int64 {
        var item = croi_bind_item_t(handle: handle, options: options, key: key, trigger: trigger, status: 1, reserved: 0)
        let bound = unsafe sys3(UInt64(CROI_SYS_OBJECT_BIND), UInt64(port), address(&item), 1)
        return bound < 0 ? bound : bound == 1 ? 0 : Int64(item.status)
    }

    @inline(__always)
    static func sys3(_ number: UInt64, _ a0: UInt64, _ a1: UInt64, _ a2: UInt64) -> Int64 {
        croi_syscall6(number, a0, a1, a2, 0, 0, 0)
    }

    /// A14r's server side: every request in the request ring answered with its slot copied to the
    /// reply ring, ringing the client's doorbell when the ring says it sleeps, until the request
    /// ring stays empty and the server may sleep.
    static func serveRing(_ requests: inout NativeRing, _ replies: inout NativeRing, bell: UInt32) {
        let slot = UnsafeMutableRawPointer.allocate(byteCount: slotSize, alignment: 8)
        defer { unsafe slot.deallocate() }
        while true {
            let ready = requests.ready()
            if ready == 0 {
                if requests.prepareSleep() { return }  // asleep: its doorbell wakes the port
                continue
            }
            for i in 0..<ready {
                unsafe requests.get(i, to: slot)
                while replies.space() == 0 {}  // never: one request in flight
                unsafe replies.put(0, from: slot)
                if replies.publish(1) { _ = croi_counter_add(bell, 1) }
            }
            _ = requests.release(ready)  // the client never waits for space
        }
    }

    /// `icount server`: one thread, one port. The channel is bound persistently for READABLE |
    /// PEER_CLOSED, req and the ring's doorbell persistently for CHANGE. Each packet gets one
    /// answer: A9 reads the one message the synchronous client sent and writes it back (no read
    /// until SHOULD_WAIT, so 3 system calls a call), A14 adds 1 to rep, A14r serves the ring. The
    /// client's end closing ends it.
    static func server() -> Never {
        var h = [UInt32](repeating: 0, count: Argument.count)
        for i in 0..<Argument.count {
            h[i] = td_startup_take(croi_pa_hnd(UInt32(CROI_PA_USER0), UInt32(i)))
            if h[i] == 0 { fail("server", 1, Int64(i)) }
        }
        var port: UInt32 = 0
        var status = unsafe sys3(UInt64(CROI_SYS_PORT_CREATE), 0, address(&port), 0)
        if status != 0 { fail("server", 2, status) }
        var base: UInt64 = 0
        status = unsafe croi_vmar_map(td_runtime_vmar_root, UInt32(CROI_VM_PERM_READ | CROI_VM_PERM_WRITE), 0,
                                      h[Int(Argument.ringVmo.rawValue)], 0, UInt64(2 * ringSpan), &base)
        if status != 0 { fail("server", 3, status) }
        guard let first = unsafe UnsafeMutableRawPointer(bitPattern: UInt(base)),
              let second = unsafe UnsafeMutableRawPointer(bitPattern: UInt(base) + UInt(ringSpan)),
              var requests = unsafe NativeRing(attaching: first, size: ringSpan, producer: false, slotSize: slotSize,
                                               format: ringFormat),
              var replies = unsafe NativeRing(attaching: second, size: ringSpan, producer: true, slotSize: slotSize,
                                              format: ringFormat) else { fail("server", 4, 0) }
        // Asleep from the start, so the client's first request rings.
        if !requests.prepareSleep() { fail("server", 5, 0) }
        // The channel last: the client's first call is answered only once every binding is made.
        status = bind(port, h[Int(Argument.request.rawValue)], change, key: keyRequest)
        if status != 0 { fail("server", 6, status) }
        status = bind(port, h[Int(Argument.ringRequest.rawValue)], change, key: keyRing)
        if status != 0 { fail("server", 7, status) }
        status = bind(port, h[Int(Argument.channel.rawValue)], UInt32(CROI_BIND_SIGNALS) | UInt32(CROI_BIND_PERSISTENT),
                      key: keyChannel, trigger: UInt64(CROI_SIGNAL_READABLE) | UInt64(CROI_SIGNAL_PEER_CLOSED))
        if status != 0 { fail("server", 8, status) }

        let bytes = UnsafeMutablePointer<UInt8>.allocate(capacity: message)
        let packet = UnsafeMutablePointer<croi_port_packet_t>.allocate(capacity: 1)
        unsafe packet.initialize(to: croi_port_packet_t())
        var got: UInt32 = 0
        while true {
            status = unsafe croi_port_wait(port, forever, packet, 0)
            if status != 0 { fail("server", 9, status) }
            let key = unsafe packet.pointee.key
            if key == keyChannel {
                status = unsafe croi_channel_read(h[Int(Argument.channel.rawValue)], 0, bytes, nil, UInt32(message), 0,
                                                  &got, nil)
                if status == Int64(CROI_ERR_SHOULD_WAIT) { continue }
                if status != 0 { break }  // PEER_CLOSED: the client is done
                _ = unsafe croi_channel_write(h[Int(Argument.channel.rawValue)], 0, bytes, got, nil, 0)
            } else if key == keyRequest {
                _ = croi_counter_add(h[Int(Argument.reply.rawValue)], 1)
            } else if key == keyRing {
                requests.endSleep()
                serveRing(&requests, &replies, bell: h[Int(Argument.ringReply.rawValue)])
            }
        }
        td_exit(0)
    }

    // MARK: A9, A14, A14r: the client side

    nonisolated(unsafe) static var callChannel: UInt32 = 0
    nonisolated(unsafe) static var requestBytes = UnsafeMutablePointer<UInt8>.allocate(capacity: 16)
    nonisolated(unsafe) static var replyBytes = UnsafeMutablePointer<UInt8>.allocate(capacity: 16)
    nonisolated(unsafe) static var callArguments = UnsafeMutablePointer<croi_channel_call_args_t>.allocate(capacity: 1)
    nonisolated(unsafe) static var callCounts = UnsafeMutablePointer<UInt32>.allocate(capacity: 2)
    nonisolated(unsafe) static var request: UInt32 = 0
    nonisolated(unsafe) static var reply: UInt32 = 0
    nonisolated(unsafe) static var replyPort: UInt32 = 0
    nonisolated(unsafe) static var packet = UnsafeMutablePointer<croi_port_packet_t>.allocate(capacity: 1)
    nonisolated(unsafe) static var ringRequestBell: UInt32 = 0
    nonisolated(unsafe) static var ringPort: UInt32 = 0
    nonisolated(unsafe) static var ringSlot = UnsafeMutablePointer<UInt64>.allocate(capacity: 8)
    nonisolated(unsafe) static var ringAnswer = UnsafeMutablePointer<UInt64>.allocate(capacity: 8)

    static func deadline(in ns: UInt64) -> UInt64 { UInt64(td_monotonic()) &+ ns }

    /// One channel_call of 16 bytes to the server.
    @inline(__always)
    static func call(_ deadline: UInt64) -> Int64 {
        let counts = unsafe callCounts
        return unsafe croi_syscall6(UInt64(CROI_SYS_CHANNEL_CALL), UInt64(callChannel), 0, deadline,
                                    address(callArguments), address(counts), address(counts + 1))
    }

    /// One doorbell cycle: ring req, sleep until the server rings rep.
    @inline(__always)
    static func doorbell(_ deadline: UInt64) -> Int64 {
        let status = croi_counter_add(request, 1)
        if status != 0 { return status }
        return unsafe croi_port_wait(replyPort, deadline, packet, 0)
    }

    /// One round trip over the rings: put the request (ringing the server only if it sleeps), then
    /// take the reply, sleeping on the port while there is none.
    @inline(__always)
    static func roundTrip(_ requests: inout NativeRing, _ replies: inout NativeRing, _ deadline: UInt64) -> Int64 {
        unsafe requests.put(0, from: ringSlot)
        if requests.publish(1) { _ = croi_counter_add(ringRequestBell, 1) }
        while replies.ready() == 0 {
            if replies.prepareSleep() {
                let status = unsafe croi_port_wait(ringPort, deadline, packet, 0)
                if status != 0 { return status }
            }
            replies.endSleep()
        }
        unsafe replies.get(0, to: ringAnswer)
        _ = replies.release(1)  // the server never waits for space
        return 0
    }

    /// The server process, and the client's ends of the two rings.
    struct Rings: ~Copyable {
        var process: UInt32
        var requests: NativeRing
        var replies: NativeRing
    }

    /// Makes the A9, A14 and A14r objects and starts the server with its ends. The client keeps
    /// the bindings it waits on: rep on replyPort, the ring's reply doorbell on ringPort. Returns
    /// the server's process and the two rings.
    static func startServer() -> Rings {
        var give = [UInt32](repeating: 0, count: Argument.count)
        var status = unsafe sys3(UInt64(CROI_SYS_CHANNEL_CREATE), 0, address(&callChannel), address(&give[0]))
        if status != 0 { fail("A9", 1, status) }

        status = unsafe sys(UInt64(CROI_SYS_COUNTER_CREATE), 0, address(&request))
        if status != 0 { fail("A14", 1, status) }
        status = unsafe sys(UInt64(CROI_SYS_COUNTER_CREATE), 0, address(&reply))
        if status != 0 { fail("A14", 1, status) }
        status = unsafe sys(UInt64(CROI_SYS_PORT_CREATE), 0, address(&replyPort))
        if status != 0 { fail("A14", 1, status) }
        status = bind(replyPort, reply, change, key: 0)
        if status != 0 { fail("A14", 2, status) }
        status = unsafe croi_handle_duplicate(request, UInt32(CROI_RIGHT_SAME_RIGHTS), &give[Int(Argument.request.rawValue)], 0)
        if status != 0 { fail("A14", 3, status) }
        status = unsafe croi_handle_duplicate(reply, UInt32(CROI_RIGHT_SAME_RIGHTS), &give[Int(Argument.reply.rawValue)], 0)
        if status != 0 { fail("A14", 3, status) }

        var vmo: UInt32 = 0
        status = unsafe sys3(UInt64(CROI_SYS_VMO_CREATE), UInt64(2 * ringSpan), 0, address(&vmo))
        if status != 0 { fail("A14r", 1, status) }
        var base: UInt64 = 0
        status = unsafe croi_vmar_map(td_runtime_vmar_root, UInt32(CROI_VM_PERM_READ | CROI_VM_PERM_WRITE), 0, vmo, 0,
                                      UInt64(2 * ringSpan), &base)
        if status != 0 { fail("A14r", 2, status) }
        guard let first = unsafe UnsafeMutableRawPointer(bitPattern: UInt(base)),
              let second = unsafe UnsafeMutableRawPointer(bitPattern: UInt(base) + UInt(ringSpan)),
              unsafe NativeRing.create(first, size: ringSpan, slotSize: slotSize, count: 64, format: ringFormat),
              unsafe NativeRing.create(second, size: ringSpan, slotSize: slotSize, count: 64, format: ringFormat),
              let requests = unsafe NativeRing(attaching: first, size: ringSpan, producer: true, slotSize: slotSize,
                                               format: ringFormat),
              let replies = unsafe NativeRing(attaching: second, size: ringSpan, producer: false, slotSize: slotSize,
                                              format: ringFormat) else { fail("A14r", 3, 0) }
        give[Int(Argument.ringVmo.rawValue)] = vmo  // our mapping keeps the VMO
        var replyBell: UInt32 = 0
        status = unsafe sys(UInt64(CROI_SYS_COUNTER_CREATE), 0, address(&ringRequestBell))
        if status != 0 { fail("A14r", 4, status) }
        status = unsafe sys(UInt64(CROI_SYS_COUNTER_CREATE), 0, address(&replyBell))
        if status != 0 { fail("A14r", 4, status) }
        status = unsafe sys(UInt64(CROI_SYS_PORT_CREATE), 0, address(&ringPort))
        if status != 0 { fail("A14r", 4, status) }
        status = bind(ringPort, replyBell, change, key: 0)
        if status != 0 { fail("A14r", 5, status) }
        status = unsafe croi_handle_duplicate(ringRequestBell, UInt32(CROI_RIGHT_SAME_RIGHTS),
                                              &give[Int(Argument.ringRequest.rawValue)], 0)
        if status != 0 { fail("A14r", 6, status) }
        // The binding was made through replyBell, so it stays here (closing it would drop the
        // binding); the server gets a copy.
        status = unsafe croi_handle_duplicate(replyBell, UInt32(CROI_RIGHT_SAME_RIGHTS),
                                              &give[Int(Argument.ringReply.rawValue)], 0)
        if status != 0 { fail("A14r", 6, status) }

        let process: UInt32
        switch Spawn.start(argument: Array("server".utf8), handles: give) {
        case .success(let handle): process = handle
        case .failure(let failure): fail("spawn", 1, failure.status)
        }
        unsafe callArguments.pointee = croi_channel_call_args_t(
            wr_bytes: address(requestBytes), wr_handles: 0, rd_bytes: address(replyBytes), rd_handles: 0,
            wr_num_bytes: UInt32(message), wr_num_handles: 0, rd_num_bytes: UInt32(message), rd_num_handles: 0)
        for i in 0..<8 { unsafe ringSlot[i] = 0xC0DE_0000 &+ UInt64(i) }
        return Rings(process: process, requests: requests, replies: replies)
    }

    /// A9, A14 and A14r, each checked once and then timed.
    static func ipc() {
        var rings = startServer()

        // A9: channel_call of 16 bytes, no handles, to the server. The first call is answered once
        // the server has made every binding.
        for i in 0..<message { unsafe requestBytes[i] = UInt8(truncatingIfNeeded: 0xA0 + i) }
        var status = call(deadline(in: 5 * second))
        if status != 0 { fail("A9", 2, status) }
        if unsafe callCounts[0] != UInt32(message) || callCounts[1] != 0 { fail("A9", 3, Int64(unsafe callCounts[0])) }
        // The first four bytes are the call's transaction id; the rest come back as sent.
        for i in 4..<message where unsafe replyBytes[i] != requestBytes[i] { fail("A9", 4, Int64(unsafe replyBytes[i])) }
        timed("A9", 5000) { _ = call(forever) }

        // A14: the doorbell cycle. Each counter_add on req wakes the server (req's CHANGE binding on
        // its port), whose counter_add on rep wakes this process.
        status = doorbell(deadline(in: second))
        if status != 0 { fail("A14", 4, status) }
        if unsafe packet.pointee.type != UInt32(CROI_PKT_TYPE_COUNTER_CHANGE) { fail("A14", 5, Int64(unsafe packet.pointee.type)) }
        var value: Int64 = 0
        status = unsafe sys(UInt64(CROI_SYS_COUNTER_READ), UInt64(reply), address(&value))
        if status != 0 || value != 1 { fail("A14", 6, value) }
        // Nothing more comes: one add a cycle, one packet.
        status = unsafe croi_port_wait(replyPort, 0, packet, 0)
        if status != Int64(CROI_ERR_TIMED_OUT) { fail("A14", 7, status) }
        timed("A14", 5000) { _ = doorbell(forever) }
        status = unsafe sys(UInt64(CROI_SYS_COUNTER_READ), UInt64(reply), address(&value))
        if status != 0 || value != 1 + Int64(reps) * 5000 { fail("A14", 8, value) }

        // A14r: A14 over the one ring, with the port doorbells: a 64-byte request slot, its copy
        // back in the reply ring.
        unsafe ringSlot[0] = 1
        status = roundTrip(&rings.requests, &rings.replies, deadline(in: second))
        if status != 0 { fail("A14r", 7, status) }
        if unsafe memcmp(ringAnswer, ringSlot, slotSize) != 0 || rings.requests.broken || rings.replies.broken {
            fail("A14r", 8, Int64(bitPattern: unsafe ringAnswer[0]))
        }
        timed("A14r", 5000) { _ = roundTrip(&rings.requests, &rings.replies, forever) }
        if rings.requests.broken || rings.replies.broken { fail("A14r", 9, 0) }

        // The server ends when its channel's peer closes.
        status = Int64(croi_handle_close(callChannel))
        if status != 0 { fail("server", 10, status) }
        var endPort: UInt32 = 0
        status = unsafe sys(UInt64(CROI_SYS_PORT_CREATE), 0, address(&endPort))
        if status != 0 { fail("server", 11, status) }
        status = bind(endPort, rings.process, UInt32(CROI_BIND_SIGNALS), key: 0, trigger: UInt64(CROI_SIGNAL_TASK_TERMINATED))
        if status != 0 { fail("server", 12, status) }
        status = unsafe croi_port_wait(endPort, deadline(in: 5 * second), packet, 0)
        if status != 0 { fail("server", 13, status) }
    }

    static func main() {
        var count: Int32 = 0
        if let argv = unsafe arguments(&count), count > 1, let word = unsafe argv[1], unsafe strcmp(word, "server") == 0 {
            server()
        }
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

        // A9, A14, A14r: they need the server process.
        ipc()

        print("ICOUNT end")
        td_exit(0)
    }
}
