import CroiRuntime

/// Which status wins when a call has two things wrong, and how far a batch
/// goes past a failed item: part of the ABI, though no call's description
/// says it. Each expectation is what the kernel did when it was written
/// (V1, 2026-12), for the calls whose handlers are to be rewritten:
/// handles, ports and binding, channels, tasks. Run with the objects
/// suite.
enum PrecedenceChecks {
    /// Not a handle: slot 0 of a generation nobody has.
    static var nothing: UInt64 { 0xFFFF_FFFC }
    /// Not a user address.
    static var nowhere: UInt64 { 0x10 }
    static var duplicable: UInt32 { 1 << 0 }
    static var transfer: UInt32 { 1 << 1 }

    static func run() {
        let port = Port()
        let counter = Handle(creating: CROI_SYS_COUNTER_CREATE)
        // The same objects, with no right to read, write or destroy.
        let weakPort = Handle(duplicating: port.handle, rights: duplicable | transfer)
        let weakCounter = Handle(duplicating: counter, rights: duplicable | transfer)
        binding(port, counter, weakPort, weakCounter)
        batches(port, counter)
        ports(port, counter, weakPort)
        tasks(counter, weakCounter)
        channels(counter)
    }

    static func binding(_ port: borrowing Port, _ counter: borrowing Handle, _ weakPort: borrowing Handle,
                        _ weakCounter: borrowing Handle) {
        let bind = CROI_SYS_OBJECT_BIND
        check(Sys.call(bind, nothing, nowhere, 0), is: Status.invalidArgs, "object_bind: count before port")
        check(Sys.call(bind, nothing, nowhere, 1), is: Status.badHandle, "object_bind: port before items")
        check(Sys.call(bind, counter.arg, nowhere, 1), is: Status.wrongType, "object_bind: port's type before items")
        check(Sys.call(bind, weakCounter.arg, nowhere, 1), is: Status.wrongType, "object_bind: type before rights")
        check(Sys.call(bind, weakPort.arg, nowhere, 1), is: Status.accessDenied, "object_bind: rights before items")
        check(Sys.call(bind, port.handle.arg, nowhere, 1), is: Status.invalidArgs, "object_bind: bad items")

        func item(_ handle: UInt64, _ options: UInt32, reserved: UInt32 = 0) -> Int64 {
            var one = InlineArray<1, croi_bind_item_t>(repeating: croi_bind_item_t(
                handle: UInt32(truncatingIfNeeded: handle), options: options, key: 1, trigger: 0, status: 1,
                reserved: reserved))
            check(Sys.call(bind, port.handle.arg, Sys.address(&one), 1), is: 0, "object_bind: the item fails")
            return Int64(one[0].status)
        }
        check(item(nothing, UInt32(CROI_BIND_SIGNALS), reserved: 1), is: Status.invalidArgs,
              "bind item: reserved before the handle")
        check(item(nothing, UInt32(CROI_BIND_SIGNALS) | 1 << 31), is: Status.invalidArgs,
              "bind item: flags before the handle")
        check(item(nothing, UInt32(CROI_BIND_INTERRUPT)), is: Status.invalidArgs,
              "bind item: persistence before the handle")
        check(item(nothing, UInt32(CROI_BIND_SIGNALS)), is: Status.badHandle, "bind item: the handle")
    }

    /// object_bind stops at its first failed item; handle_close goes on.
    static func batches(_ port: borrowing Port, _ counter: borrowing Handle) {
        let good = port.item(counter, UInt32(CROI_BIND_SIGNALS), key: 2, trigger: UInt64(CROI_COUNTER_POSITIVE))
        var items = InlineArray<3, croi_bind_item_t>(repeating: good)
        items[1].handle = UInt32(truncatingIfNeeded: nothing)
        check(port.bind(&items), is: 1, "object_bind: one bound before the bad item")
        check(Int64(items[0].status), is: 0, "object_bind: the first item's status")
        check(Int64(items[1].status), is: Status.badHandle, "object_bind: the bad item's status")
        check(Int64(items[2].status), is: 1, "object_bind: nothing written past it")

        var spare: UInt32 = 0
        check(Sys.duplicate(counter.arg, UInt64(CROI_RIGHT_SAME_RIGHTS), &spare), is: 0, "a spare handle")
        var handles: (UInt32, UInt32) = (UInt32(truncatingIfNeeded: nothing), spare)
        check(Sys.call(CROI_SYS_HANDLE_CLOSE, Sys.address(&handles), 2), is: Status.badHandle,
              "handle_close: the bad handle's status")
        check(Int64(croi_handle_close(spare)), is: Status.badHandle, "handle_close: and the one after it closed")
    }

    static func ports(_ port: borrowing Port, _ counter: borrowing Handle, _ weakPort: borrowing Handle) {
        let wait = CROI_SYS_PORT_WAIT
        let many = UInt64(CROI_PORT_MAX_PACKETS) + 1
        check(Sys.call(wait, nothing, 0, nowhere, many), is: Status.invalidArgs, "port_wait: count before port")
        check(Sys.call(wait, nothing, 0, nowhere, 1), is: Status.invalidArgs, "port_wait: packets before port")
        var packet = croi_port_packet_t()
        check(Sys.call(wait, nothing, 0, Sys.address(&packet), 1), is: Status.badHandle, "port_wait: no port")
        check(Sys.call(wait, weakPort.arg, 0, Sys.address(&packet), 1), is: Status.accessDenied,
              "port_wait: rights before the deadline")
        let cancel = CROI_SYS_PORT_CANCEL
        check(Sys.call(cancel, nothing, nothing, 1), is: Status.badHandle, "port_cancel: neither handle")
        check(Sys.call(cancel, counter.arg, nothing, 1), is: Status.wrongType, "port_cancel: port before source")
        check(Sys.call(cancel, weakPort.arg, nothing, 1), is: Status.accessDenied,
              "port_cancel: the port's rights before the source")
        check(Sys.call(cancel, port.handle.arg, nothing, 1), is: Status.badHandle, "port_cancel: no source")
        var out: UInt32 = 0
        check(Sys.call(CROI_SYS_PORT_CREATE, 1 << 31, nowhere), is: Status.invalidArgs, "port_create: both bad")
        check(Sys.call(CROI_SYS_PORT_CREATE, 1 << 31, Sys.address(&out)), is: Status.invalidArgs,
              "port_create: options")
    }

    static func tasks(_ counter: borrowing Handle, _ weakCounter: borrowing Handle) {
        check(Sys.call(CROI_SYS_TASK_KILL, weakCounter.arg), is: Status.accessDenied, "task_kill: rights before type")
        let suspend = CROI_SYS_TASK_SUSPEND
        check(Sys.call(suspend, nothing, nowhere), is: Status.badHandle, "task_suspend: handle before out")
        check(Sys.call(suspend, weakCounter.arg, nowhere), is: Status.accessDenied, "task_suspend: rights before out")
        check(Sys.call(suspend, counter.arg, nowhere), is: Status.invalidArgs, "task_suspend: out before type")
        check(Sys.call(CROI_SYS_JOB_CREATE, nothing, 1, nowhere), is: Status.invalidArgs,
              "job_create: options before the job")
        check(Sys.call(CROI_SYS_THREAD_CREATE, nothing, 0, 0, 1, nowhere), is: Status.invalidArgs,
              "thread_create: options before the process")
        var out: UInt32 = 0
        check(Sys.call(CROI_SYS_THREAD_CREATE, nothing, 0, 0, 0, Sys.address(&out)), is: Status.badHandle,
              "thread_create: no process")
        check(Sys.call(CROI_SYS_THREAD_CREATE, counter.arg, 0, 0, 0, nowhere), is: Status.invalidArgs,
              "thread_create: out before the process's type")
        check(Sys.call(CROI_SYS_THREAD_START, counter.arg), is: Status.wrongType, "thread_start: not a thread")
        check(Sys.call(CROI_SYS_PROCESS_START, counter.arg, nothing), is: Status.wrongType,
              "process_start: the process before the thread")
    }

    static func channels(_ counter: borrowing Handle) {
        check(Sys.writeChannel(nothing, bytes: nowhere, count: 1, handles: 0, handleCount: 0), is: Status.badHandle,
              "channel_write: channel before bytes")
        check(Sys.writeChannel(counter.arg, bytes: nowhere, count: 1, handles: 0, handleCount: 0),
              is: Status.wrongType, "channel_write: type before bytes")
        var actual: UInt64 = 0
        check(Sys.readChannel(nothing, 0, bytes: nowhere, handles: 0, capacity: 1, &actual), is: Status.badHandle,
              "channel_read: channel before bytes")
        var first: UInt32 = 0, second: UInt32 = 0
        check(Sys.call(CROI_SYS_CHANNEL_CREATE, 1, nowhere, nowhere), is: Status.invalidArgs,
              "channel_create: both bad")
        check(Sys.call(CROI_SYS_CHANNEL_CREATE, 0, Sys.address(&first), Sys.address(&second)), is: 0, "a channel")
        let near = Handle(adopting: first)
        do {
            let far = Handle(adopting: second)
            check(Sys.writeChannel(near.arg, bytes: nowhere, count: 1, handles: 0, handleCount: 0),
                  is: Status.invalidArgs, "channel_write: bad bytes")
            _ = far
        }
        check(Sys.writeChannel(near.arg, bytes: nowhere, count: 1, handles: 0, handleCount: 0),
              is: Status.invalidArgs, "channel_write: bytes before the closed peer")
        check(Sys.readChannel(near.arg, 0, bytes: nowhere, handles: 0, capacity: 1, &actual), is: Status.peerClosed,
              "channel_read: the closed peer before bytes")
    }
}
